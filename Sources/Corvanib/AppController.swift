import AppKit
import AVFoundation
import ApplicationServices
import Combine
import IOKit.hid
import CorvanibCore
import ServiceManagement

/// What happens to the text once it has been transcribed.
enum OutputMode: String {
    case paste, copy
}

/// Visual style of the dictation overlay.
enum OverlayStyle: String, CaseIterable, Identifiable {
    case notch
    case compactNotch
    case floater
    case bottomCapsule

    var id: String { rawValue }

    /// True for overlay styles rendered by `FloatingPillController`.
    var usesFloatingPanel: Bool {
        switch self {
        case .floater, .bottomCapsule: true
        case .notch, .compactNotch: false
        }
    }

    var localizedName: String {
        switch self {
        case .notch: String(localized: "Notch", comment: "Overlay style option that expands from the top notch of the screen.")
        case .compactNotch: String(localized: "Compact Notch", comment: "Overlay style option that drops a small visualization directly underneath the notch.")
        case .floater: String(localized: "Floating Companion", comment: "Overlay style option that floats as an interactive draggable pixel corvid companion.")
        case .bottomCapsule: String(localized: "Bottom Capsule", comment: "Overlay style option that appears as a compact bottom-centered capsule without the companion.")
        }
    }

    var symbol: String {
        switch self {
        case .notch: "menubar.dock.rectangle"
        case .compactNotch: "waveform"
        case .floater: "capsule.inset.filled"
        case .bottomCapsule: "capsule"
        }
    }
}

/// Tabs in the Settings window, used for deep-linking (e.g. opening Labs/Sync settings from Quill or Conspiracy).
enum SettingsTab: Int {
    case general = 0
    case models = 1
    case dictionary = 2
    case modules = 3
    case labs = 4
    case about = 5
}

/// The dictation lifecycle the UI switches on; the pipeline's own state carries the error payload.
enum DictationStatus: Equatable {
    case idle, preparing, listening, transcribing, tidying, rewriting, error
}

/// Dedicated high-frequency audio-level publisher so 12–47 Hz meter updates only invalidate the tiny
/// audio-reactive subviews (crow/bars/HUD) instead of broadcasting `objectWillChange` to all 22 `AppController` views.
@MainActor
final class AudioLevelMeter: ObservableObject {
    @Published private(set) var level: Float = 0

    func update(_ newLevel: Float) {
        let clamped = max(0, min(1, newLevel))
        guard abs(clamped - level) > 0.004 || (clamped == 0 && level != 0) else { return }
        level = clamped
    }
}

/// Off-main-thread snapshot of model install states and disk sizes so SwiftUI `body` evaluations
/// in `SettingsView` and `MenuContent` never execute synchronous `FileManager.enumerator` walks.
struct ModelStorageSnapshot: Equatable, Sendable {
    var speechBytes: [SpeechModel: Int64] = [:]
    var installedSpeech: Set<SpeechModel> = []
    var cleanupBytes: [CleanupModel: Int64] = [:]
    var installedCleanup: Set<CleanupModel> = []
    var diarizationBytes: [DiarizationModel: Int64] = [:]
    var installedDiarization: Set<DiarizationModel> = []
    var totalBytesUsed: Int64 = 0
    var hasLoaded = false

    static let empty = ModelStorageSnapshot()

    static func captureOnBackgroundThread() -> ModelStorageSnapshot {
        var snap = ModelStorageSnapshot()
        for model in SpeechModel.allCases {
            if model.isInstalled {
                snap.installedSpeech.insert(model)
                snap.speechBytes[model] = model.installedBytes
            }
        }
        for model in CleanupModel.allCases {
            if model.isInstalled {
                snap.installedCleanup.insert(model)
                snap.cleanupBytes[model] = model.installedBytes
            }
        }
        for model in DiarizationModel.allCases {
            if model.isInstalled {
                snap.installedDiarization.insert(model)
                snap.diarizationBytes[model] = model.installedBytes
            }
        }
        snap.totalBytesUsed = ModelStorage.totalBytesUsed
        snap.hasLoaded = true
        return snap
    }
}

@MainActor
final class AppController: ObservableObject {
    /// Fn / Globe: the default because it rarely clashes with other apps.
    static let defaultHotkey = Shortcut.fn
    /// ⌥⇧V, with the key code of whichever key types V on the current layout.
    static func defaultPasteLast(keyCode: Int = 9) -> Shortcut { Shortcut(keys: [keyCode], modifiers: [.option, .shift]) }

    @Published var status: DictationStatus = .idle {
        didSet {
            // Every way out of listening passes here, before the stop sound, so the speakers are back for it.
            if oldValue == .listening && status != .listening { restoreOutput() }
            if !isInAppOverlaySuppressed {
                OverlayPresenter.shared.update(controller: self)
            }
            // Every dictation restarts the countdown once it settles, and any work stops it.
            if status == .idle || status == .error {
                scheduleIdleUnload()
                gitSync.notifyActivityStateChanged()
            } else {
                idleUnloadTask?.cancel()
                idleUnloadTask = nil
            }
        }
    }
    @Published var errorMessage: String?
    /// Model download/removal failures, kept separate so dictation/paste errors never bleed into Settings › Models.
    @Published private(set) var modelErrorMessage: String?
    /// The typed error behind `errorMessage`; the overlay picks its screen from `kind`, never from the text.
    @Published private(set) var lastError: DictationError?
    @Published private(set) var isPreparing = false
    /// True while a dictation press is reloading models that were unloaded for idle/memory pressure.
    @Published private(set) var isReloadingForDictation = false
    @Published private(set) var prepareDescription = ""
    @Published private(set) var prepareTarget: PrepareProgress.Target?
    @Published private(set) var prepareStage: PrepareProgress.Stage?
    @Published private(set) var prepareFraction: Double?
    let audioLevelMeter = AudioLevelMeter()
    var audioLevel: Float { audioLevelMeter.level }
    @Published private(set) var liveTranscript = "" {
        didSet {
            guard liveTranscript != oldValue else { return }
            if !isInAppOverlaySuppressed {
                OverlayPresenter.shared.updateLiveTranscript(controller: self)
            }
        }
    }
    let microphoneLevelMeter = AudioLevelMeter()
    var microphoneLevel: Float { microphoneLevelMeter.level }
    @Published private(set) var inputDeviceName = String(localized: "Default microphone", comment: "Name shown for the microphone when macOS does not report a device name.")
    @Published var lastResult: DictationResult?
    @Published var cleanupDuration: TimeInterval?
    @Published var lastInserted: String?
    /// Recent dictations for the menu; in memory only, so quitting forgets them.
    @Published var history = DictationHistory(limit: AppController.storedHistoryLimit())
    @Published var historyLimit = AppController.storedHistoryLimit() {
        didSet {
            UserDefaults.standard.set(historyLimit, forKey: "historyLimit")
            history.limit = historyLimit
        }
    }
    @Published var cleanupNotice: String?
    /// Clean, non-error note explaining how automatic language routing handled the last dictation.
    @Published var languageRoutingNotice: String?
    /// True while an on-demand re-clean pass is running.
    @Published var isRecleaning = false
    /// A short, non-error message for the menu, such as the recording hitting its length limit.
    @Published private(set) var notice: String?
    @Published private(set) var listeningStartedAt: Date?
    @Published var outputMode = OutputMode(rawValue: UserDefaults.standard.string(forKey: "outputMode") ?? "") ?? .paste {
        didSet { UserDefaults.standard.set(outputMode.rawValue, forKey: "outputMode") }
    }
    @Published var smartSpacingAndCasing = UserDefaults.standard.object(forKey: "smartSpacingAndCasing") as? Bool ?? true {
        didSet { UserDefaults.standard.set(smartSpacingAndCasing, forKey: "smartSpacingAndCasing") }
    }
    /// Opt-in Beta: streams raw words live into the focused input box and visibly reworks them as you speak.
    @Published var liveTextStreamingEnabled = UserDefaults.standard.bool(forKey: "liveTextStreamingEnabled") {
        didSet {
            guard liveTextStreamingEnabled != oldValue else { return }
            UserDefaults.standard.set(liveTextStreamingEnabled, forKey: "liveTextStreamingEnabled")
            DiagnosticLog.log(.settings, "live text streaming \(liveTextStreamingEnabled ? "on" : "off")")
            Task { [pipeline, liveTextStreamingEnabled] in
                await pipeline.setLiveInFieldStreaming(liveTextStreamingEnabled)
            }
        }
    }
    /// The pinned microphone's UID; nil follows the system default. Keeping Bluetooth headsets out of their phone-quality mode is the usual reason to pin one.
    @Published var preferredInputDeviceUID = UserDefaults.standard.string(forKey: "preferredInputDeviceUID") {
        didSet {
            UserDefaults.standard.set(preferredInputDeviceUID, forKey: "preferredInputDeviceUID")
            Task { [pipeline, preferredInputDeviceUID] in await pipeline.setInputDeviceUID(preferredInputDeviceUID) }
            if microphoneMeter.isRunning { startMicrophoneMeter() }
        }
    }
    @Published private(set) var inputDevices = AudioDevices.inputDevices()
    @Published var voiceIsolationEnabled = UserDefaults.standard.bool(forKey: "voiceIsolationEnabled") {
        didSet {
            guard voiceIsolationEnabled != oldValue else { return }
            UserDefaults.standard.set(voiceIsolationEnabled, forKey: "voiceIsolationEnabled")
            DiagnosticLog.log(.settings, "voice isolation \(voiceIsolationEnabled ? "on" : "off")")
            Task { [pipeline, voiceIsolationEnabled] in await pipeline.setVoiceIsolationEnabled(voiceIsolationEnabled) }
        }
    }
    @Published var showLivePreview = UserDefaults.standard.object(forKey: "showLivePreview") as? Bool ?? true {
        didSet {
            guard showLivePreview != oldValue else { return }
            UserDefaults.standard.set(showLivePreview, forKey: "showLivePreview")
            DiagnosticLog.log(.settings, "live preview \(showLivePreview ? "on" : "off")")
            OverlayPresenter.shared.updateLiveTranscript(controller: self)
        }
    }
    var activeMaximumDuration: TimeInterval { DictationPipeline.streamingMaximumDuration }
    @Published var playSounds = UserDefaults.standard.object(forKey: "playSounds") as? Bool ?? true { didSet { UserDefaults.standard.set(playSounds, forKey: "playSounds") } }
    @Published var muteWhileListening = UserDefaults.standard.bool(forKey: "muteWhileListening") {
        didSet {
            UserDefaults.standard.set(muteWhileListening, forKey: "muteWhileListening")
            if muteWhileListening { if status == .listening { muteOutput() } } else { restoreOutput() }
        }
    }
    @Published var cleanupLevel = AppController.storedCleanupLevel() {
        didSet {
            UserDefaults.standard.set(cleanupLevel.rawValue, forKey: "cleanupLevel")
            Task { [pipeline, cleanupLevel] in await pipeline.setCleanupLevel(cleanupLevel) }
        }
    }
    @Published private(set) var cleanupModel = AppController.storedCleanupModel()
    /// The Hugging Face model and prompt behind `CleanupModel.custom`, once the user has set one up.
    @Published private(set) var customCleanup = CustomCleanupModel.stored
    @Published private(set) var speechModel = AppController.storedSpeechModel()
    @Published var speechTranscriptMode = AppController.storedSpeechTranscriptMode() {
        didSet {
            guard speechTranscriptMode != oldValue else { return }
            UserDefaults.standard.set(speechTranscriptMode.rawValue, forKey: "speechTranscriptMode")
            DiagnosticLog.log(.settings, "speech transcript mode \(speechTranscriptMode.rawValue)")
            Task { [pipeline, speechTranscriptMode] in await pipeline.setTranscriptMode(speechTranscriptMode) }
        }
    }
    @Published var speechLanguage = AppController.storedSpeechLanguage() {
        didSet {
            guard speechLanguage != oldValue else { return }
            UserDefaults.standard.set(speechLanguage.rawValue, forKey: "speechLanguage")
            DiagnosticLog.log(.settings, "speech language \(speechLanguage.rawValue)")
            Task { [pipeline, speechLanguage] in await pipeline.setSpeechLanguage(speechLanguage) }
        }
    }
    @Published var fuzzyDictionaryMatching = AppController.storedFuzzyDictionaryMatching() {
        didSet {
            guard fuzzyDictionaryMatching != oldValue else { return }
            UserDefaults.standard.set(fuzzyDictionaryMatching, forKey: "fuzzyDictionaryMatching")
            DiagnosticLog.log(.settings, "fuzzy dictionary matching \(fuzzyDictionaryMatching ? "on" : "off")")
            Task { [pipeline, fuzzyDictionaryMatching] in await pipeline.setFuzzyDictionaryMatching(fuzzyDictionaryMatching) }
        }
    }
    /// Strictly opt-in local JSONL dictation log for personal dictionary tuning.
    @Published var dictationLogEnabled = AppController.storedDictationLogEnabled() {
        didSet {
            guard dictationLogEnabled != oldValue else { return }
            UserDefaults.standard.set(dictationLogEnabled, forKey: Self.dictationLogEnabledKey)
            DiagnosticLog.log(.settings, "dictation log \(dictationLogEnabled ? "on" : "off")")
            if dictationLogEnabled {
                pruneDictationLogIfNeeded()
            } else {
                refreshDictationLogStats()
            }
        }
    }
    @Published var dictationLogRetention = AppController.storedDictationLogRetention() {
        didSet {
            guard dictationLogRetention != oldValue else { return }
            UserDefaults.standard.set(dictationLogRetention.rawValue, forKey: Self.dictationLogRetentionKey)
            DiagnosticLog.log(.settings, "dictation log retention \(dictationLogRetention.rawValue)")
            pruneDictationLogIfNeeded()
        }
    }
    @Published var dictationLogEntryCount = 0
    @Published var dictationLogByteCount: Int64 = 0
    @Published var mcpConfig: MCPPrivacyConfig = MCPPrivacyConfig.load(from: AppStorage.shared.mcpConfigURL())
    @Published var contextIndexStats: ContextIndexStats = .empty
    var contextIndexStore: ContextIndexStore?
    var contextIndexSyncer: ContextIndexSyncer?
    var lastActiveMeetingSnapshotAt: Date?
    /// Bumped whenever model files change on disk so views re-read install state and sizes.
    @Published private(set) var storageRevision = 0 {
        didSet { refreshModelStorageSnapshot() }
    }
    @Published private(set) var modelStorageSnapshot = ModelStorageSnapshot.empty
    private var modelStorageRefreshTask: Task<Void, Never>?

    func refreshModelStorageSnapshot() {
        modelStorageRefreshTask?.cancel()
        modelStorageRefreshTask = Task { [weak self] in
            let snapshot = await Task.detached(priority: .utility) {
                ModelStorageSnapshot.captureOnBackgroundThread()
            }.value
            guard !Task.isCancelled, let self else { return }
            if self.modelStorageSnapshot != snapshot {
                self.modelStorageSnapshot = snapshot
            }
        }
    }

    func isSpeechModelInstalled(_ model: SpeechModel) -> Bool {
        modelStorageSnapshot.hasLoaded ? modelStorageSnapshot.installedSpeech.contains(model) : model.isInstalled
    }

    func speechModelInstalledBytes(_ model: SpeechModel) -> Int64 {
        modelStorageSnapshot.hasLoaded ? (modelStorageSnapshot.speechBytes[model] ?? 0) : model.installedBytes
    }

    func isCleanupModelInstalled(_ model: CleanupModel) -> Bool {
        modelStorageSnapshot.hasLoaded ? modelStorageSnapshot.installedCleanup.contains(model) : model.isInstalled
    }

    func cleanupModelInstalledBytes(_ model: CleanupModel) -> Int64 {
        modelStorageSnapshot.hasLoaded ? (modelStorageSnapshot.cleanupBytes[model] ?? 0) : model.installedBytes
    }

    func isDiarizationModelInstalled(_ model: DiarizationModel) -> Bool {
        modelStorageSnapshot.hasLoaded ? modelStorageSnapshot.installedDiarization.contains(model) : model.isInstalled
    }

    func diarizationModelInstalledBytes(_ model: DiarizationModel) -> Int64 {
        modelStorageSnapshot.hasLoaded ? (modelStorageSnapshot.diarizationBytes[model] ?? 0) : model.installedBytes
    }
    @Published var cleanupEnabled = AppController.storedCleanupEnabled() {
        didSet {
            guard cleanupEnabled != oldValue else { return }
            UserDefaults.standard.set(cleanupEnabled, forKey: "cleanupEnabled")
            let enabled = cleanupEnabled
            if enabled {
                pipelineLoaded = false
                if !cleanupModel.isInstalled { markModelsNotReady() }
            }
            let previous = cleanupToggleTask
            cleanupToggleTask = Task {
                await previous?.value
                await self.applyCleanupEnabled(enabled)
            }
        }
    }
    /// Skips English-only clean-up models for non-English transcripts (or routes to a custom multilingual fallback).
    @Published var autoRouteCleanupByLanguage = AppController.storedAutoRouteCleanupByLanguage() {
        didSet {
            guard autoRouteCleanupByLanguage != oldValue else { return }
            UserDefaults.standard.set(autoRouteCleanupByLanguage, forKey: "autoRouteCleanupByLanguage")
            DiagnosticLog.log(.settings, "auto-route clean-up by language \(autoRouteCleanupByLanguage)")
            Task { [pipeline, autoRouteCleanupByLanguage] in await pipeline.setAutoRouteCleanupByLanguage(autoRouteCleanupByLanguage) }
        }
    }
    /// When enabled alongside `autoRouteCleanupByLanguage`, routes non-English dictations to the installed custom GGUF.
    @Published var useCustomCleanupFallback = AppController.storedUseCustomCleanupFallback() {
        didSet {
            guard useCustomCleanupFallback != oldValue else { return }
            UserDefaults.standard.set(useCustomCleanupFallback, forKey: "useCustomCleanupFallback")
            DiagnosticLog.log(.settings, "use custom clean-up fallback \(useCustomCleanupFallback)")
            Task { [pipeline, useCustomCleanupFallback] in await pipeline.setUseCustomCleanupFallback(useCustomCleanupFallback) }
        }
    }
    /// How long Corvanib may sit idle before it frees the models. Off by default, so reloading never surprises anyone.
    @Published var idleUnload = IdleUnloadTimeout(rawValue: UserDefaults.standard.integer(forKey: "idleUnloadMinutes")) ?? .default {
        didSet {
            UserDefaults.standard.set(idleUnload.rawValue, forKey: "idleUnloadMinutes")
            DiagnosticLog.log(.settings, "idle unload \(idleUnload == .never ? "off" : "after \(idleUnload.rawValue) min")")
            scheduleIdleUnload()
        }
    }
    @Published var overlayStyle = OverlayStyle(rawValue: UserDefaults.standard.string(forKey: "overlayStyle") ?? "") ?? .notch {
        didSet {
            guard overlayStyle != oldValue else { return }
            UserDefaults.standard.set(overlayStyle.rawValue, forKey: "overlayStyle")
            DiagnosticLog.log(.settings, "overlay style \(overlayStyle.rawValue)")
            OverlayPresenter.shared.updateStyle(controller: self)
        }
    }
    @Published var hasCustomFloaterPosition = FloaterPosition.hasSaved
    @Published var floaterSize: FloaterSize = FloaterSize.load() {
        didSet {
            guard floaterSize != oldValue else { return }
            UserDefaults.standard.set(floaterSize.rawValue, forKey: FloaterSize.defaultsKey)
            DiagnosticLog.log(.settings, "floater size \(floaterSize.rawValue)")
            OverlayPresenter.shared.updateFloaterSize(floaterSize)
        }
    }
    @Published var corvidSpecies: CorvidSpecies = CorvidSpecies.load() {
        didSet {
            guard corvidSpecies != oldValue else { return }
            corvidSpecies.save()
            DiagnosticLog.log(.settings, "corvid companion \(corvidSpecies.rawValue)")
            OverlayPresenter.shared.updateCorvidSpecies(corvidSpecies)
        }
    }
    var openSettingsHandler: (() -> Void)?
    /// Optional tab selection requested when opening Settings programmatically (e.g. `openSyncSettings()`).
    @Published var requestedSettingsTab: SettingsTab?
    /// Set when `openSyncSettings()` is called so `LabsSettings` expands and scrolls to Git Sync once.
    @Published var requestedGitSyncFocus = false
    weak var menuBarWindow: NSWindow?
    private var lastTargetApplication: NSRunningApplication?
    var currentTargetApplicationInfo: (name: String?, bundleID: String?) {
        (lastTargetApplication?.localizedName, lastTargetApplication?.bundleIdentifier)
    }
    private var workspaceActivationObserver: NSObjectProtocol?
    @Published var isPracticing = false {
        didSet {
            guard isPracticing != oldValue else { return }
            OverlayPresenter.shared.update(controller: self)
        }
    }
    @Published var showOnboarding = false {
        didSet {
            if showOnboarding {
                OnboardingWindowPresenter.shared.show(controller: self)
                ensurePermissionPollingRunning()
            } else {
                isPracticing = false
                stopMicrophoneMeter()
                OnboardingWindowPresenter.shared.close()
            }
        }
    }
    @Published private(set) var microphoneGranted = false
    @Published private(set) var inputMonitoringGranted = false
    @Published private(set) var accessibilityGranted = false
    @Published private(set) var screenRecordingGranted = false
    @Published private(set) var modelsReady = UserDefaults.standard.bool(forKey: "modelsReady")
    /// True once the pipeline has loaded the models in this process (modelsReady only says they are on disk).
    var pipelineLoaded = false
    /// What starts and stops a dictation: keys, modifiers and mouse buttons held together.
    @Published var hotkey = AppController.storedShortcut("dictationShortcut", legacyKeyCode: "hotkeyCode", legacyModifiers: "hotkeyModifiers", fallback: AppController.defaultHotkey) {
        didSet {
            hotkeyTrigger.reset()
            if !heldHotkey && dictationTriggerMachine.forceRelease() == .stop {
                syncTriggerState()
                enqueueFlow { await self.finishRecording() }
            }
            save(hotkey, forKey: "dictationShortcut")
        }
    }
    /// A second shortcut that does the same as `hotkey`. Empty until the user records one.
    @Published var alternateHotkey = AppController.storedShortcut("alternateDictationShortcut", legacyKeyCode: "", legacyModifiers: "", fallback: Shortcut()) {
        didSet {
            alternateTrigger.reset()
            if !heldHotkey && dictationTriggerMachine.forceRelease() == .stop {
                syncTriggerState()
                enqueueFlow { await self.finishRecording() }
            }
            save(alternateHotkey, forKey: "alternateDictationShortcut")
        }
    }
    @Published var mode = DictationMode.load() {
        didSet { mode.save() }
    }
    /// True while a dictation or rewrite session is latched hands-free (Toggle, Hybrid tap, or overlay click).
    @Published private(set) var isRecordingLatched = false
    /// The shortcut that re-pastes the last dictation; ⌥⇧V until the user records another.
    @Published var pasteLast = AppController.storedShortcut("pasteLastShortcut", legacyKeyCode: "pasteLastKeyCode", legacyModifiers: "pasteLastModifiers", fallback: AppController.defaultPasteLast(keyCode: Int(PasteKeyCode.current()))) {
        didSet { pasteTrigger.reset(); save(pasteLast, forKey: "pasteLastShortcut") }
    }
    /// Optional shortcut that re-pastes the raw transcript of the last dictation. Empty until recorded.
    @Published var pasteRawLast = AppController.storedShortcut("pasteRawLastShortcut", legacyKeyCode: "", legacyModifiers: "", fallback: Shortcut()) {
        didSet { pasteRawTrigger.reset(); save(pasteRawLast, forKey: "pasteRawLastShortcut") }
    }
    /// Optional shortcut that rewrites the currently selected text with a spoken instruction. Empty until recorded.
    @Published var rewriteHotkey = AppController.storedShortcut("rewriteShortcut", legacyKeyCode: "", legacyModifiers: "", fallback: Shortcut()) {
        didSet {
            rewriteTrigger.reset()
            if rewriteTriggerMachine.forceRelease() == .stop {
                syncTriggerState()
                enqueueFlow { await self.finishRewriteRecording() }
            }
            save(rewriteHotkey, forKey: "rewriteShortcut")
        }
    }
    /// Optional modules that can be individually enabled or disabled in Settings › Modules (Conspiracy, Talon) or Settings › Labs (Quill). All are off by default.
    @Published var conspiracyEnabled = CorvanibModule.isEnabled(.conspiracy) {
        didSet {
            guard conspiracyEnabled != oldValue else { return }
            if !conspiracyEnabled && murderMode.isRecording {
                conspiracyEnabled = true
                return
            }
            CorvanibModule.setEnabled(conspiracyEnabled, for: .conspiracy)
            DiagnosticLog.log(.settings, "module conspiracy \(conspiracyEnabled ? "on" : "off")")
            murderModeTrigger.reset()
            syncSwallowedShortcuts()
            if !conspiracyEnabled {
                MurderModeWindowPresenter.shared.close()
            }
        }
    }
    @Published var talonEnabled = CorvanibModule.isEnabled(.talon) {
        didSet {
            guard talonEnabled != oldValue else { return }
            CorvanibModule.setEnabled(talonEnabled, for: .talon)
            DiagnosticLog.log(.settings, "module talon \(talonEnabled ? "on" : "off")")
            screenshotTrigger.reset()
            syncSwallowedShortcuts()
            if !talonEnabled {
                screenshotSession.cancelCapture()
                screenshotSession.closeEditor()
                DockHelperManager.shared.deactivate(.talon)
            }
        }
    }
    @Published var quillEnabled = CorvanibModule.isEnabled(.quill) {
        didSet {
            guard quillEnabled != oldValue else { return }
            CorvanibModule.setEnabled(quillEnabled, for: .quill)
            DiagnosticLog.log(.settings, "module quill \(quillEnabled ? "on" : "off")")
            quillTrigger.reset()
            syncSwallowedShortcuts()
            if !quillEnabled {
                QuillWindowPresenter.shared.close()
            }
        }
    }
    /// Optional shortcut that opens or focuses the standalone Murder Mode window. Empty until recorded.
    @Published var murderModeHotkey = AppController.storedShortcut("murderModeShortcut", legacyKeyCode: "", legacyModifiers: "", fallback: Shortcut()) {
        didSet {
            murderModeTrigger.reset()
            save(murderModeHotkey, forKey: "murderModeShortcut")
        }
    }
    /// Optional shortcut that starts a screenshot capture. Empty until recorded.
    @Published var screenshotHotkey = AppController.storedShortcut("screenshotShortcut", legacyKeyCode: "", legacyModifiers: "", fallback: Shortcut()) {
        didSet {
            screenshotTrigger.reset()
            save(screenshotHotkey, forKey: "screenshotShortcut")
        }
    }
    /// Optional shortcut that opens or focuses the standalone Quill notes window. Empty until recorded.
    @Published var quillHotkey = AppController.storedShortcut("quillShortcut", legacyKeyCode: "", legacyModifiers: "", fallback: Shortcut()) {
        didSet {
            quillTrigger.reset()
            save(quillHotkey, forKey: "quillShortcut")
        }
    }
    private static let screenshotSaveDirectoryKey = "screenshotSaveDirectoryPath"
    /// Folder where screenshots saved from the Screenshot Editor are written.
    @Published var screenshotSaveDirectory = AppController.storedScreenshotSaveDirectory() {
        didSet {
            let defaultDir = AppStorage.shared.defaultScreenshotsDirectory().standardizedFileURL
            if screenshotSaveDirectory.standardizedFileURL == defaultDir {
                UserDefaults.standard.removeObject(forKey: Self.screenshotSaveDirectoryKey)
            } else {
                UserDefaults.standard.set(screenshotSaveDirectory.path, forKey: Self.screenshotSaveDirectoryKey)
            }
        }
    }
    /// Default typeface used for new Talon text boxes and voice callouts.
    @Published var talonDefaultFont: AnnotationFont = TalonTypographyDefaults.loadFont() {
        didSet {
            guard talonDefaultFont != oldValue, !isSyncingTalonDefaults else { return }
            isSyncingTalonDefaults = true
            defer { isSyncingTalonDefaults = false }
            TalonTypographyDefaults.save(font: talonDefaultFont)
        }
    }
    /// Default font size (points, clamped to `10...64`) used for new Talon text boxes and voice callouts.
    @Published var talonDefaultFontSize: CGFloat = TalonTypographyDefaults.loadFontSize() {
        didSet {
            let clamped = AnnotationFont.clampedFontSize(talonDefaultFontSize)
            if talonDefaultFontSize != clamped {
                talonDefaultFontSize = clamped
                return
            }
            guard talonDefaultFontSize != oldValue, !isSyncingTalonDefaults else { return }
            isSyncingTalonDefaults = true
            defer { isSyncingTalonDefaults = false }
            TalonTypographyDefaults.save(fontSize: talonDefaultFontSize)
        }
    }
    private var isSyncingTalonDefaults = false
    private var talonTypographyDefaultsCancellable: AnyCancellable?
    private var murderModeCancellables: Set<AnyCancellable> = []
    private var gitSyncCancellables: Set<AnyCancellable> = []
    /// Hook invoked when the user triggers a screenshot capture from the global shortcut or menu bar.
    /// The second parameter indicates whether the Corvanib menu bar window was just dismissed and
    /// capture should wait a beat before snapshotting displays.
    var onScreenshotCaptureRequested: ((ScreenshotCaptureMode, Bool) -> Void)?
    /// Hook letting an active Screenshot Editor consume global dictation hotkey presses/releases.
    var onGlobalDictationForScreenshotEditor: ((Bool) -> Bool)?

    let dictionary: DictionaryStore
    let dictationLogStore = DictationLogStore()
    let stats: DictationStatsStore
    let pipeline: DictationPipeline
    let murderMode: MurderModeController
    let quill: QuillController
    let gitSync: GitSyncController
    private(set) lazy var screenshotSession: ScreenshotSessionController = makeScreenshotSession()
    private var appearanceObservation: NSKeyValueObservation?
    private var hotkeyMonitor: HotkeyMonitor?
    private var hotkeyTrigger = ShortcutTrigger()
    private var alternateTrigger = ShortcutTrigger()
    private var pasteTrigger = ShortcutTrigger()
    private var pasteRawTrigger = ShortcutTrigger()
    var rewriteTrigger = ShortcutTrigger()
    private var murderModeTrigger = ShortcutTrigger()
    private var screenshotTrigger = ShortcutTrigger()
    private var quillTrigger = ShortcutTrigger()
    var dictationTriggerMachine = DictationTriggerMachine()
    var rewriteTriggerMachine = DictationTriggerMachine()
    var quillTriggerMachine = DictationTriggerMachine()
    /// Selected text captured when a Voice Rewrite session starts; nil during normal dictation.
    var pendingRewriteSelection: String?
    /// Active Screenshot Editor voice-annotation callbacks; nil during normal dictation.
    var pendingVoiceAnnotation: PendingVoiceAnnotation?
    @Published var voiceAnnotationPhase: VoiceAnnotationPhase = .idle
    /// Keeps the main dictation overlay suppressed while a voice annotation is active or draining to `.idle`.
    var isSuppressingOverlayForVoiceAnnotation = false
    /// Tracks whether `stateTask` already consumed `.error` for the current voice annotation before its `catch` block ran.
    var voiceAnnotationErrorConsumed = false
    var isVoiceAnnotationOverlaySuppressed: Bool {
        pendingVoiceAnnotation != nil || isSuppressingOverlayForVoiceAnnotation
    }
    /// Active Quill in-app voice dictation callbacks; nil during normal dictation.
    var pendingQuillDictation: PendingQuillDictation?
    @Published var quillDictationPhase: QuillDictationPhase = .idle
    /// Keeps the main dictation overlay suppressed while Quill live dictation is active or draining to `.idle`.
    var isSuppressingOverlayForQuill = false
    /// Tracks whether `stateTask` already consumed `.error` for the current Quill dictation before its `catch` block ran.
    var quillDictationErrorConsumed = false
    var isInAppOverlaySuppressed: Bool {
        isVoiceAnnotationOverlaySuppressed || isQuillOverlaySuppressed
    }
    /// True while either dictation shortcut is down.
    private var heldHotkey: Bool { hotkeyTrigger.isActive || alternateTrigger.isActive }
    private var stateTask: Task<Void, Never>?
    private let outputMuter = OutputMuter()
    private var muteTask: Task<Void, Never>?
    private var levelTask: Task<Void, Never>?
    private var partialTranscriptTask: Task<Void, Never>?
    private var liveTranscriptTask: Task<Void, Never>?
    private var progressTask: Task<Void, Never>?
    private var eventsTask: Task<Void, Never>?
    private let liveStreamSession = LiveTextStreamSession()
    /// The one chain every recording step runs on, so a release can never overtake a press.
    private var flowTask: Task<Void, Never>?
    private var prepareTask: Task<Void, Error>?
    private var idleUnloadTask: Task<Void, Never>?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    /// Bumped by every prepare and by `cancelPreparing()`, so a prepare that finishes late leaves the UI alone.
    private var prepareGeneration = 0
    /// Set while a cancelled download's error is still on its way through the pipeline's state stream.
    private var ignoreNextPipelineError = false
    private var inputGrantedAtLaunch = false
    private var permissionPollTask: Task<Void, Never>?
    private var permissionPollingActive = false
    private let microphoneMeter = MicrophoneMeter()
    private var cleanupToggleTask: Task<Void, Never>?
    private var deviceObserver: AudioDeviceObserver?
    private var resumeSetupAfterInputGrant = false
    private var activationObserver: NSObjectProtocol?
    private var terminationObserver: NSObjectProtocol?
    private var isTerminatingAfterMeetingSave = false

    /// The saved shortcut, or the one older versions stored as a key code plus modifier flags, or the default.
    private static func storedShortcut(_ key: String, legacyKeyCode: String, legacyModifiers: String, fallback: Shortcut) -> Shortcut {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: key), let shortcut = try? JSONDecoder().decode(Shortcut.self, from: data), !shortcut.isEmpty { return shortcut }
        guard let code = defaults.object(forKey: legacyKeyCode) as? Int else { return fallback }
        return Shortcut(legacyKeyCode: code, modifiers: defaults.object(forKey: legacyModifiers) as? Int ?? 0)
    }

    private func save(_ shortcut: Shortcut, forKey key: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(shortcut), forKey: key)
        syncSwallowedShortcuts()
    }

    private func syncSwallowedShortcuts() {
        var shortcuts: [Shortcut] = [hotkey, alternateHotkey, pasteLast, pasteRawLast, rewriteHotkey]
        if conspiracyEnabled { shortcuts.append(murderModeHotkey) }
        if talonEnabled { shortcuts.append(screenshotHotkey) }
        if quillEnabled { shortcuts.append(quillHotkey) }
        hotkeyMonitor?.swallowing = shortcuts
    }

    private static func storedScreenshotSaveDirectory() -> URL {
        if let path = UserDefaults.standard.string(forKey: screenshotSaveDirectoryKey), !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return AppStorage.shared.defaultScreenshotsDirectory()
    }

    private static func storedHistoryLimit() -> Int {
        UserDefaults.standard.object(forKey: "historyLimit") as? Int ?? DictationHistory.defaultLimit
    }

    /// New installs get Corvanib Clean Tagger (68M); anyone who already downloaded an earlier built-in model and never chose keeps it.
    private static func storedCleanupModel() -> CleanupModel {
        if let stored = UserDefaults.standard.string(forKey: "cleanupModel"), let model = CleanupModel(storedRawValue: stored), model != .custom || CustomCleanupModel.stored != nil { return model }
        if !CleanupModel.corvanibTagger68M.isInstalled {
            if CleanupModel.corvanibTagger32M.isInstalled { return .corvanibTagger32M }
            if CleanupModel.corvanibClean1_7B.isInstalled { return .corvanibClean1_7B }
            if CleanupModel.corvanibClean1_7BQ4.isInstalled { return .corvanibClean1_7BQ4 }
            if CleanupModel.corvanibCleanV2.isInstalled { return .corvanibCleanV2 }
            if CleanupModel.corvanibClean.isInstalled { return .corvanibClean }
        }
        return .corvanibTagger68M
    }

    private static func storedSpeechModel() -> SpeechModel {
        SpeechModel(rawValue: UserDefaults.standard.string(forKey: "speechModel") ?? "") ?? .parakeetV3
    }

    private static func storedSpeechTranscriptMode() -> SpeechTranscriptMode {
        SpeechTranscriptMode(rawValue: UserDefaults.standard.string(forKey: "speechTranscriptMode") ?? "") ?? .verbatim
    }

    private static func storedSpeechLanguage() -> SpeechLanguage {
        SpeechLanguage(rawValue: UserDefaults.standard.string(forKey: "speechLanguage") ?? "") ?? .auto
    }

    private static func storedCleanupEnabled() -> Bool {
        UserDefaults.standard.object(forKey: "cleanupEnabled") as? Bool ?? true
    }

    private static func storedCleanupLevel() -> CleanupLevel {
        CleanupLevel(rawValue: UserDefaults.standard.string(forKey: "cleanupLevel") ?? "") ?? .balanced
    }

    private static func storedFuzzyDictionaryMatching() -> Bool {
        UserDefaults.standard.object(forKey: "fuzzyDictionaryMatching") as? Bool ?? true
    }

    var permissionsReady: Bool { microphoneGranted && inputMonitoringGranted && accessibilityGranted }
    /// True while a dictation is actively recording, transcribing, or being tidied.
    var isDictating: Bool {
        switch status {
        case .listening, .transcribing, .tidying, .rewriting: true
        case .idle, .preparing, .error: false
        }
    }
    /// The menu-bar item's accessibility label: the app name and what it is doing.
    var menuTitle: String { String(localized: "Corvanib · \(statusText)", comment: "Accessibility label of the menu-bar item: the app name, a middle dot, then the current state such as Listening.") }

    /// Display string for the readers that still show text (the menu bar title, Settings, onboarding).
    var statusText: String {
        switch status {
        case .idle: String(localized: "Idle", comment: "Dictation state: nothing is happening.")
        case .preparing: String(localized: "Preparing", comment: "Dictation state: the models are loading.")
        case .listening: String(localized: "Listening", comment: "Dictation state: the microphone is recording.")
        case .transcribing: String(localized: "Transcribing", comment: "Dictation state: speech is being turned into text.")
        case .tidying: String(localized: "Tidying", comment: "Dictation state: the clean-up model is rewriting the transcript.")
        case .rewriting: String(localized: "Rewriting", comment: "Dictation state: the local language model is rewriting selected text.")
        case .error: String(localized: "Error", comment: "Dictation state: the last dictation failed.")
        }
    }

    /// The app's own wording for a failure whose kind it knows, so no English text from the package reaches the UI.
    /// Only `.other` keeps the package's message, which is the only one the app cannot describe itself.
    static func localizedMessage(for error: Error) -> String {
        guard let error = error as? DictationError else { return error.localizedDescription }
        switch error.kind {
        case .microphoneDenied:
            return String(localized: "Corvanib can’t use the microphone. Allow it in System Settings › Privacy & Security › Microphone.", comment: "Error shown when microphone permission was refused.")
        case .noMicrophone:
            return String(localized: "No microphone found. Pick an input in System Settings › Sound.", comment: "Error shown when no usable microphone exists.")
        case .microphoneChanged:
            return String(localized: "The microphone changed while Corvanib was listening. Try again.", comment: "Error shown when the audio input route changed mid-recording.")
        case .modelsNotReady:
            return String(localized: "Corvanib is still setting up its local models. Try again in a moment.", comment: "Error shown when dictation starts before the models finished loading.")
        case .modelChanged:
            return String(localized: "The model changed while Corvanib was working. Try again.", comment: "Error shown when a model switch interrupted a dictation.")
        case .busy:
            return String(localized: "Corvanib is busy with another dictation. Try again in a moment.", comment: "Error shown when a dictation is started while one is already running.")
        case .rewriteModelUnavailable:
            switch VoiceRewriteModelResolver.currentAppleAvailability() {
            case .appleIntelligenceNotEnabled:
                return String(localized: "Voice Rewrite needs Apple Intelligence (turn it on in System Settings › Apple Intelligence & Siri) or a custom model in Settings › Models.", comment: "Error shown when Voice Rewrite is triggered while Apple Intelligence is disabled and no custom GGUF model is installed.")
            case .modelNotReady:
                return String(localized: "Apple Intelligence is still preparing its on-device model. Try again shortly, or configure a custom model in Settings › Models.", comment: "Error shown when Voice Rewrite is triggered while Apple Intelligence assets are still downloading and no custom GGUF model is installed.")
            case .deviceNotEligible, .unsupportedOS, .available:
                return String(localized: "Voice Rewrite needs Apple Intelligence or a custom model in Settings › Models.", comment: "Error shown when Voice Rewrite is triggered without Apple Intelligence or an installed custom GGUF model.")
            }
        case .noSelectedText:
            return String(localized: "Select some text first, then use the Voice Rewrite shortcut.", comment: "Error shown when Voice Rewrite is triggered with no text selected.")
        case .other:
            return error.message
        }
    }

    init(bundleMigration: AppBundleMigration.Outcome = .notNeeded) {
        Diagnostics.start()
        AppBundleMigrator.completePostMigrationIfNeeded(outcome: bundleMigration)
        let migration = AppStorage.shared.migrateIfNeeded()
        switch migration.sharedOutcome {
        case .migrated:
            DiagnosticLog.log(.app, "migrated Application Support folder from Murmur to Corvanib")
        case .merged:
            DiagnosticLog.log(.app, "merged legacy Murmur Application Support folder into Corvanib")
        case .fallbackToLegacy(let reason):
            DiagnosticLog.log(.app, "could not migrate Murmur Application Support folder, using legacy path: \(reason)")
        case .current:
            break
        }
        if !migration.renamedModelFiles.isEmpty {
            DiagnosticLog.log(.models, "migrated legacy model files: \(migration.renamedModelFiles.joined(separator: ", "))")
        }
        let store = DictionaryStore()
        dictionary = store
        stats = DictationStatsStore()
        pipeline = DictationPipeline(
            dictionary: store,
            cleanupModel: AppController.storedCleanupModel(),
            speechModel: AppController.storedSpeechModel(),
            cleanupEnabled: AppController.storedCleanupEnabled(),
            cleanupLevel: AppController.storedCleanupLevel(),
            preferredInputDeviceUID: UserDefaults.standard.string(forKey: "preferredInputDeviceUID"),
            transcriptMode: AppController.storedSpeechTranscriptMode(),
            speechLanguage: AppController.storedSpeechLanguage(),
            voiceIsolationEnabled: UserDefaults.standard.bool(forKey: "voiceIsolationEnabled"),
            autoRouteCleanupByLanguage: AppController.storedAutoRouteCleanupByLanguage(),
            useCustomCleanupFallback: AppController.storedUseCustomCleanupFallback(),
            fuzzyDictionaryMatching: AppController.storedFuzzyDictionaryMatching()
        )
        murderMode = MurderModeController(dictationPipeline: pipeline, dictionary: store)
        quill = QuillController(dictionary: store)
        gitSync = GitSyncController()
        murderMode.attach(appController: self)
        quill.attach(appController: self)
        configureGitSync()
        murderMode.$recordingState
            .dropFirst()
            .sink { [weak self] state in
                switch state {
                case .preparing, .recording, .paused, .finalizing:
                    Task { @MainActor [weak self] in
                        self?.cancelQuillDictationIfActive()
                    }
                case .idle, .error:
                    break
                }
            }
            .store(in: &murderModeCancellables)
        murderMode.$holdingPreLiveView
            .dropFirst()
            .sink { [weak self] holding in
                guard holding else { return }
                Task { @MainActor [weak self] in
                    self?.cancelQuillDictationIfActive()
                }
            }
            .store(in: &murderModeCancellables)
        configureScreenshots()
        configureDockHelpers()
        configureContextIndex()
        talonTypographyDefaultsCancellable = NotificationCenter.default
            .publisher(for: TalonTypographyDefaults.didChangeNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isSyncingTalonDefaults else { return }
                    self.isSyncingTalonDefaults = true
                    defer { self.isSyncingTalonDefaults = false }
                    let latestFont = TalonTypographyDefaults.loadFont()
                    if self.talonDefaultFont != latestFont {
                        self.talonDefaultFont = latestFont
                    }
                    let latestSize = TalonTypographyDefaults.loadFontSize()
                    if self.talonDefaultFontSize != latestSize {
                        self.talonDefaultFontSize = latestSize
                    }
                }
            }
        Task.detached(priority: .utility) { MeetingPipeline.cleanupOrphanedScratch() }
        deviceObserver = AudioDevices.observeChanges { [weak self] in Task { @MainActor in self?.devicesChanged() } }
        refreshPermissions()
        logSettings()
        inputGrantedAtLaunch = inputMonitoringGranted
        if UserDefaults.standard.bool(forKey: "corvanibRelaunchAfterInputGrant") || UserDefaults.standard.bool(forKey: "murmurRelaunchAfterInputGrant") {
            resumeSetupAfterInputGrant = true
            UserDefaults.standard.removeObject(forKey: "corvanibRelaunchAfterInputGrant")
            UserDefaults.standard.removeObject(forKey: "murmurRelaunchAfterInputGrant")
            UserDefaults.standard.set(3, forKey: "onboardingStep")
        }
        hotkeyMonitor = HotkeyMonitor { [weak self] tracker in self?.handleShortcuts(tracker) }
        syncSwallowedShortcuts()
        hotkeyMonitor?.onEscape = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if MenuBarController.shared.isPresented {
                    MenuBarController.shared.dismiss()
                    return
                }
                if self.screenshotSession.isCapturing {
                    self.screenshotSession.cancelCapture()
                    return
                }
                if self.screenshotSession.isEditorKeyWindow && self.pendingVoiceAnnotation != nil {
                    return
                }
                if self.pendingQuillDictation != nil {
                    self.cancelQuillDictation()
                    return
                }
                self.cancelDictation()
            }
        }
        hotkeyMonitor?.onForceRelease = { [weak self] in
            self?.handleForcedHotkeyRelease()
        }
        if dictationLogEnabled {
            pruneDictationLogIfNeeded()
        }
        subscribeToPipeline()
        if liveTextStreamingEnabled {
            Task { [pipeline] in await pipeline.setLiveInFieldStreaming(true) }
        }
        observeMemoryPressure()
        BrandAssets.applyDockIcon()
        appearanceObservation = NSApplication.shared.observe(\.effectiveAppearance) { _, _ in Task { @MainActor in BrandAssets.applyDockIcon() } }
        OverlayPresenter.shared.update(controller: self)
        refreshModelStorageSnapshot()
        ensurePermissionPollingRunning()
        if let currentFrontmost = NSWorkspace.shared.frontmostApplication,
           currentFrontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            lastTargetApplication = currentFrontmost
        }
        workspaceActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            Task { @MainActor in self?.handleActivatedApplication(app) }
        }
        activationObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                let snapshot = await Task.detached(priority: .utility) {
                    AppController.readPermissionSnapshot()
                }.value
                self?.applyPermissionSnapshot(snapshot)
            }
        }
        terminationObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            // An edit made in the last debounce window would otherwise be lost on quit.
            MainActor.assumeIsolated { DockHelperManager.shared.terminateAll(); self?.quill.flushPendingSave(); self?.restoreOutput(); self?.dictionary.flush(); self?.stats.flush(); self?.freeCleanupModelBeforeExit(); Diagnostics.end() }
        }
        if modelsReady { Task { await prepare() } }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-obSettings") {
            Task { try? await Task.sleep(for: .seconds(2)); NSApp.activate(); NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) }
        }
        if let i = ProcessInfo.processInfo.arguments.firstIndex(of: "-obIsland"), ProcessInfo.processInfo.arguments.indices.contains(i + 1) {
            let name = ProcessInfo.processInfo.arguments[i + 1]
            listeningStartedAt = Date().addingTimeInterval(name == "warning" ? -(DictationPipeline.maximumDuration - 25) : -4)
            audioLevelMeter.update(0.6)
            Task { try? await Task.sleep(for: .seconds(2)); OverlayPresenter.shared.debugShow(name, controller: self) }
        }
        if let i = ProcessInfo.processInfo.arguments.firstIndex(of: "-obCompactNotch"), ProcessInfo.processInfo.arguments.indices.contains(i + 1) {
            let name = ProcessInfo.processInfo.arguments[i + 1]
            overlayStyle = .compactNotch
            listeningStartedAt = Date().addingTimeInterval(name == "warning" ? -(DictationPipeline.maximumDuration - 25) : -4)
            audioLevelMeter.update(0.6)
            Task { try? await Task.sleep(for: .seconds(1.5)); OverlayPresenter.shared.debugShow(name, controller: self, compact: true) }
        }
        if let i = ProcessInfo.processInfo.arguments.firstIndex(of: "-obFloater"), ProcessInfo.processInfo.arguments.indices.contains(i + 1) {
            let name = ProcessInfo.processInfo.arguments[i + 1]
            overlayStyle = .floater
            listeningStartedAt = Date().addingTimeInterval(name == "warning" ? -(DictationPipeline.maximumDuration - 25) : -4)
            audioLevelMeter.update(0.6)
            Task { try? await Task.sleep(for: .seconds(1.5)); OverlayPresenter.shared.debugShowFloater(name, controller: self) }
        }
        if let i = ProcessInfo.processInfo.arguments.firstIndex(of: "-obCapsule"), ProcessInfo.processInfo.arguments.indices.contains(i + 1) {
            let name = ProcessInfo.processInfo.arguments[i + 1]
            overlayStyle = .bottomCapsule
            listeningStartedAt = Date().addingTimeInterval(name == "warning" ? -(DictationPipeline.maximumDuration - 25) : -4)
            audioLevelMeter.update(0.6)
            Task { try? await Task.sleep(for: .seconds(1.5)); OverlayPresenter.shared.debugShowFloater(name, controller: self, capsuleOnly: true) }
        }
        let debugMurderMode: MurderModeController.DebugMode? = {
            let args = ProcessInfo.processInfo.arguments
            if args.contains("-obMurderModeSetup") { return .setup }
            if args.contains("-obMurderModeLive") { return .live }
            if args.contains("-obMurderModeReader") { return .reader }
            if args.contains("-obMurderMode") { return .empty }
            return nil
        }()
        if let debugMurderMode {
            murderMode.applyDebugMode(debugMurderMode)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                guard let self else { return }
                MurderModeWindowPresenter.shared.show(controller: self)
            }
        }
        if ProcessInfo.processInfo.arguments.contains("-obQuill") {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                guard let self else { return }
                QuillWindowPresenter.shared.show(controller: self)
            }
        }
        #endif
        DispatchQueue.main.async { [weak self] in
            let args = ProcessInfo.processInfo.arguments
            let debugOnboarding = args.contains("-obStep")
            let debugMurder = args.contains("-obMurderMode")
                || args.contains("-obMurderModeSetup")
                || args.contains("-obMurderModeLive")
                || args.contains("-obMurderModeReader")
            let debugQuill = args.contains("-obQuill")
            guard let self, !debugMurder, !debugQuill else { return }
            let modelsPending = !self.modelsReady && !self.modelsSkipped
            guard debugOnboarding || !self.permissionsReady || modelsPending || !UserDefaults.standard.bool(forKey: "onboardingFinished") || self.resumeSetupAfterInputGrant else { return }
            self.resumeSetupAfterInputGrant = false
            self.showOnboarding = true
        }
    }

    private nonisolated static func readPermissionSnapshot() -> (microphone: Bool, inputMonitoring: Bool, accessibility: Bool, screenRecording: Bool) {
        let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let access = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
        let input = CGPreflightListenEventAccess() || access == kIOHIDAccessTypeGranted
        let ax = AXIsProcessTrusted()
        let screen = CGPreflightScreenCaptureAccess()
        return (mic, input, ax, screen)
    }

    private func applyPermissionSnapshot(_ snapshot: (microphone: Bool, inputMonitoring: Bool, accessibility: Bool, screenRecording: Bool)) {
        let before = (microphoneGranted, inputMonitoringGranted, accessibilityGranted, screenRecordingGranted)
        // Guard each `@Published` write so unchanged polls never broadcast `objectWillChange` or force menu bar / Settings relayouts.
        if microphoneGranted != snapshot.microphone { microphoneGranted = snapshot.microphone }
        if inputMonitoringGranted != snapshot.inputMonitoring { inputMonitoringGranted = snapshot.inputMonitoring }
        if accessibilityGranted != snapshot.accessibility { accessibilityGranted = snapshot.accessibility }
        if screenRecordingGranted != snapshot.screenRecording { screenRecordingGranted = snapshot.screenRecording }
        if before != snapshot {
            DiagnosticLog.log(.settings, "permissions: microphone \(microphoneGranted) · input monitoring \(inputMonitoringGranted) · accessibility \(accessibilityGranted) · screen recording \(screenRecordingGranted)")
        }
        if accessibilityGranted && !(hotkeyMonitor?.isUsingEventTap ?? true) {
            hotkeyMonitor?.upgradeToEventTap()
        }
    }

    func refreshPermissions() {
        applyPermissionSnapshot(Self.readPermissionSnapshot())
    }

    /// The choices that change which code paths dictation takes; none of them identify the user.
    private func logSettings() {
        let speechSummary = speechModel.isCohere ? "\(speechModel.shortName) (\(speechTranscriptMode.rawValue), \(speechLanguage.rawValue))" : speechModel.shortName
        DiagnosticLog.log(.settings, "speech \(speechSummary) · clean-up \(cleanupEnabled ? "\(cleanupModel.shortName), \(cleanupLevel)" : "off") · mode \(mode.rawValue) · output \(outputMode.rawValue) · smart context \(smartSpacingAndCasing) · live stream \(liveTextStreamingEnabled) · overlay \(overlayStyle.rawValue) · voice isolation \(voiceIsolationEnabled) · live preview \(showLivePreview) · modules conspiracy=\(conspiracyEnabled) talon=\(talonEnabled) quill=\(quillEnabled) · alternate shortcut \(!alternateHotkey.isEmpty) · rewrite shortcut \(!rewriteHotkey.isEmpty) · screenshot shortcut \(!screenshotHotkey.isEmpty) · quill shortcut \(!quillHotkey.isEmpty) · dictation log \(dictationLogEnabled) · sounds \(playSounds)")
        DiagnosticLog.log(.settings, "models on disk: speech \(speechModel.isInstalled) · clean-up \(cleanupModel.isInstalled) · flagged ready \(modelsReady) · launch at login \(launchAtLogin)")
        DiagnosticLog.log(.settings, "permissions: microphone \(microphoneGranted) · input monitoring \(inputMonitoringGranted) · accessibility \(accessibilityGranted) · screen recording \(screenRecordingGranted)")
    }

    /// Keeps the fast permission poll running while a window that shows permission state is open.
    func setPermissionPolling(active: Bool) {
        permissionPollingActive = active
        if active {
            ensurePermissionPollingRunning()
        }
    }

    /// Poll only when permissions are still missing or a window displaying live permission state is open.
    /// Once all permissions are granted and Onboarding/Settings are closed, stop background polling completely
    /// (activation observer still refreshes asynchronously whenever Corvanib becomes active).
    private var needsPermissionPolling: Bool { !permissionsReady || showOnboarding || permissionPollingActive }

    private func ensurePermissionPollingRunning() {
        guard needsPermissionPolling else { return }
        if permissionPollTask != nil { return }
        startPermissionPolling()
    }

    private func startPermissionPolling() {
        permissionPollTask?.cancel()
        permissionPollTask = Task { [weak self] in
            defer { self?.permissionPollTask = nil }
            while !Task.isCancelled {
                guard let self, self.needsPermissionPolling else { return }
                try? await Task.sleep(for: .seconds(1.0))
                guard !Task.isCancelled, self.needsPermissionPolling else { return }
                // Perform synchronous TCC/IOHID/AX IPC off the main actor so polling never stalls UI or event delivery.
                let snapshot = await Task.detached(priority: .utility) {
                    AppController.readPermissionSnapshot()
                }.value
                guard !Task.isCancelled else { return }
                self.applyPermissionSnapshot(snapshot)
            }
        }
    }

    var setupComplete: Bool { permissionsReady && modelsReady }
    var microphoneAuthorization: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }
    var inputMonitoringAuthorization: String {
        switch IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) {
        case kIOHIDAccessTypeGranted: return String(localized: "Granted", comment: "Permission state: the user allowed it.")
        case kIOHIDAccessTypeDenied: return String(localized: "Denied", comment: "Permission state: the user refused it.")
        default: return inputMonitoringGranted ? String(localized: "Granted", comment: "Permission state: the user allowed it.") : String(localized: "Pending", comment: "Permission state: the user has not answered yet.")
        }
    }
    var inputNeedsRelaunch: Bool { inputMonitoringGranted && !inputGrantedAtLaunch }

    func requestMicrophone() async {
        microphoneGranted = await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: .audio) { continuation.resume(returning: $0) }
        }
        if microphoneGranted { startMicrophoneMeter() }
    }

    func requestInputMonitoring() {
        _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        _ = CGRequestListenEventAccess()
        refreshPermissions()
    }

    func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        accessibilityGranted = AXIsProcessTrustedWithOptions(options)
        if accessibilityGranted && !(hotkeyMonitor?.isUsingEventTap ?? true) {
            hotkeyMonitor?.upgradeToEventTap()
        }
    }

    func requestScreenRecordingPermission() {
        _ = CGRequestScreenCaptureAccess()
        ScreenshotPermissionPrompt.openSystemSettings()
        refreshPermissions()
    }

    func openScreenRecordingSettings() {
        ScreenshotPermissionPrompt.openSystemSettings()
    }

    /// Localized progress text built from the pipeline's typed target and stage.
    var localizedPrepareDescription: String {
        switch (prepareTarget, prepareStage) {
        case (.speech(let model), .preparing):
            return String(localized: "Preparing \(model.shortName)", comment: "Progress label while the speech model is being downloaded or loaded.")
        case (.cleanup(let model), .downloading):
            return String(localized: "Downloading \(model.shortName)", comment: "Progress label while the clean-up model is downloading.")
        case (.cleanup(let model), .loading):
            return String(localized: "Loading \(model.shortName)", comment: "Progress label while the clean-up model is loading into memory.")
        case (.ready, _):
            return String(localized: "Ready", comment: "Status pill: the model is downloaded and ready to use.")
        default:
            return prepareDescription
        }
    }

    func prepare() async {
        guard !isPreparing else { return }
        DiagnosticLog.log(.models, "app: prepare requested")
        isPreparing = true
        prepareDescription = ""
        prepareTarget = nil
        prepareStage = nil
        prepareFraction = nil
        errorMessage = nil
        modelErrorMessage = nil
        lastError = nil
        prepareGeneration &+= 1
        let generation = prepareGeneration
        // Held so `cancelPreparing()` can stop a download that would otherwise run to completion.
        let task = Task { [pipeline] in try await pipeline.prepare() }
        prepareTask = task
        do {
            try await task.value
            guard generation == prepareGeneration else { return }
            pipelineLoaded = true
            modelsReady = true
            UserDefaults.standard.set(true, forKey: "modelsReady")
            UserDefaults.standard.removeObject(forKey: "modelsSkipped")
            scheduleIdleUnload()
        } catch {
            // The pipeline reports the failure through its state stream; a cancelled download is not a failure.
            guard generation == prepareGeneration else { return }
            modelErrorMessage = AppController.localizedMessage(for: error)
            markModelsNotReady()
        }
        guard generation == prepareGeneration else { return }
        isPreparing = false
        prepareTarget = nil
        prepareStage = nil
        prepareTask = nil
    }

    /// Downloads and verifies the active clean-up model even while clean-up is switched off, so the Download button
    /// in Settings › Models and Save and download in the custom model sheet always work.
    private func downloadCleanupModel() async {
        guard !isPreparing else { return }
        DiagnosticLog.log(.models, "app: cleanup model download requested")
        isPreparing = true
        prepareDescription = ""
        prepareTarget = nil
        prepareStage = nil
        prepareFraction = nil
        modelErrorMessage = nil
        prepareGeneration &+= 1
        let generation = prepareGeneration
        let task = Task { [pipeline] in try await pipeline.downloadCleanupModel() }
        prepareTask = task
        do {
            try await task.value
            guard generation == prepareGeneration else { return }
        } catch {
            guard generation == prepareGeneration else { return }
            modelErrorMessage = AppController.localizedMessage(for: error)
        }
        guard generation == prepareGeneration else { return }
        isPreparing = false
        prepareTarget = nil
        prepareStage = nil
        prepareTask = nil
    }

    /// Abandons an in-flight download or model load. The downloader keeps its `.part` file, so the next attempt resumes.
    func cancelPreparing() {
        guard isPreparing else { return }
        DiagnosticLog.log(.models, "app: prepare cancelled by the user")
        prepareGeneration &+= 1
        prepareTask?.cancel()
        prepareTask = nil
        isPreparing = false
        prepareDescription = ""
        prepareTarget = nil
        prepareStage = nil
        prepareFraction = nil
        errorMessage = nil
        modelErrorMessage = nil
        lastError = nil
        // The pipeline reports the cancelled download as an error; the user asked for it, so keep it out of the UI.
        ignoreNextPipelineError = true
        if !modelsOnDisk { markModelsNotReady() }
        if status == .preparing { status = .idle }
    }

    /// Routes every key and mouse event to `input` and keeps it from the system while a shortcut is recorded.
    /// Returns `tapped: false` when events can only be observed, not consumed.
    func beginShortcutCapture(_ input: @escaping (ShortcutTracker.Input) -> Void) -> (token: Int, tapped: Bool) {
        hotkeyMonitor?.beginCapture(input) ?? (0, false)
    }
    func endShortcutCapture(token: Int) { hotkeyMonitor?.endCapture(token: token) }

    private var isOnPracticeStep: Bool {
        showOnboarding && UserDefaults.standard.integer(forKey: "onboardingStep") == SetupStep.practice.rawValue
    }

    private func handleShortcuts(_ tracker: ShortcutTracker) {
        if pasteTrigger.update(pasteLast, with: tracker) == .pressed {
            // Pasting posts keystrokes; keep that out of the event tap's callback, which the system times out when slow.
            Task { @MainActor in self.pasteLastDictation() }
        }
        if !pasteRawLast.isEmpty, pasteRawTrigger.update(pasteRawLast, with: tracker) == .pressed {
            Task { @MainActor in self.pasteRawLastDictation() }
        }
        if conspiracyEnabled, !murderModeHotkey.isEmpty, murderModeTrigger.update(murderModeHotkey, with: tracker) == .pressed {
            Task { @MainActor in self.toggleMurderMode() }
        }
        if talonEnabled, !screenshotHotkey.isEmpty, screenshotTrigger.update(screenshotHotkey, with: tracker) == .pressed {
            Task { @MainActor in self.triggerScreenshotCapture(mode: .region, fromMenu: false) }
        }
        if quillEnabled, !quillHotkey.isEmpty, quillTrigger.update(quillHotkey, with: tracker) == .pressed {
            Task { @MainActor in self.toggleQuill() }
        }
        handleRewriteShortcut(tracker)
        // Both shortcuts drive one dictation: it starts on the first press and, in hold mode, ends once both are up.
        let wasHeld = heldHotkey
        let primary = hotkeyTrigger.update(hotkey, with: tracker)
        let alternate = alternateTrigger.update(alternateHotkey, with: tracker)
        let edge: ShortcutTrigger.Edge?
        if primary == .pressed || alternate == .pressed { edge = wasHeld ? nil : .pressed }
        else if primary == .released || alternate == .released { edge = heldHotkey ? nil : .released }
        else { edge = nil }
        guard let edge else { return }
        if onGlobalDictationForScreenshotEditor?(edge == .pressed) == true { return }
        if handleGlobalDictationForQuill(edge, at: ProcessInfo.processInfo.systemUptime) { return }
        handleDictationEdge(edge, at: ProcessInfo.processInfo.systemUptime)
    }

    func syncTriggerState() {
        let latched = dictationTriggerMachine.isLatched || rewriteTriggerMachine.isLatched
        if isRecordingLatched != latched {
            isRecordingLatched = latched
        }
    }

    func resetTriggerSessions() {
        dictationTriggerMachine.reset()
        rewriteTriggerMachine.reset()
        syncTriggerState()
    }

    private func handleForcedHotkeyRelease() {
        hotkeyTrigger.reset()
        alternateTrigger.reset()
        pasteTrigger.reset()
        pasteRawTrigger.reset()
        rewriteTrigger.reset()
        murderModeTrigger.reset()
        screenshotTrigger.reset()
        quillTrigger.reset()
        let dictationAction = dictationTriggerMachine.forceRelease()
        let rewriteAction = rewriteTriggerMachine.forceRelease()
        let quillAction = quillTriggerMachine.forceRelease()
        syncTriggerState()
        if dictationAction == .stop {
            DiagnosticLog.log(.hotkey, "forced release ended active dictation press")
            enqueueFlow { await self.finishRecording() }
        }
        if rewriteAction == .stop {
            DiagnosticLog.log(.hotkey, "forced release ended active rewrite press")
            enqueueFlow { await self.finishRewriteRecording() }
        }
        if quillAction == .stop {
            DiagnosticLog.log(.hotkey, "forced release ended active Quill dictation press")
            quill.stopDictation()
        }
        if pendingVoiceAnnotation != nil {
            _ = onGlobalDictationForScreenshotEditor?(false)
        }
    }

    private func handleDictationEdge(_ edge: ShortcutTrigger.Edge, at now: TimeInterval) {
        if edge == .pressed && rewriteTriggerMachine.isLatched {
            DiagnosticLog.log(.hotkey, "dictation shortcut pressed while rewrite is latched; stopping rewrite")
            rewriteTriggerMachine.reset()
            syncTriggerState()
            enqueueFlow { await self.finishRecording() }
            return
        }
        if rewriteTriggerMachine.isHolding { return }

        let canStart = (status == .idle || status == .error) && !murderMode.isRecording
        let previousPhase = dictationTriggerMachine.phase
        let action = dictationTriggerMachine.handle(edge, mode: mode, at: now, canStart: canStart)
        syncTriggerState()
        DiagnosticLog.log(.hotkey, "dictation shortcut \(edge) (\(mode.rawValue) mode, \(previousPhase) -> \(dictationTriggerMachine.phase), action \(action)) · status \(status)")
        switch action {
        case .start:
            if isOnPracticeStep { isPracticing = true; lastResult = nil }
            enqueueFlow { await self.beginRecording() }
        case .stop:
            enqueueFlow { await self.finishRecording() }
        case .none:
            break
        }
    }

    /// Runs one recording step after the previous one, so a key release can never overtake its press.
    func enqueueFlow(_ operation: @escaping @MainActor () async -> Void) {
        let previous = flowTask
        flowTask = Task { @MainActor in
            if let previous {
                await withTaskCancellationHandler {
                    await previous.value
                } onCancel: {
                    previous.cancel()
                }
            }
            guard !Task.isCancelled else { return }
            await operation()
        }
    }

    func beginRecording() async {
        guard !murderMode.isRecording, pendingVoiceAnnotation == nil, pendingQuillDictation == nil else {
            DiagnosticLog.log(.app, "begin ignored: Murder Mode, voice annotation, or Quill dictation is active")
            resetTriggerSessions()
            return
        }
        guard permissionsReady else {
            DiagnosticLog.log(.app, "begin ignored: permissions missing (mic \(microphoneGranted), input monitoring \(inputMonitoringGranted), accessibility \(accessibilityGranted))")
            resetTriggerSessions()
            showOnboarding = true
            return
        }
        clearVoiceAnnotationOverlaySuppression()
        clearQuillOverlaySuppression()
        ignoreNextPipelineError = false
        errorMessage = nil
        lastError = nil
        notice = nil
        // After "Skip for now" the shortcut must not start a large download on its own.
        if !modelsReady && modelsSkipped {
            resetTriggerSessions()
            errorMessage = String(localized: "Download the models in Settings › Models to start dictating.", comment: "Error shown when the user skipped the model download and then presses the dictation shortcut.")
            status = .error
            return
        }
        if isOnPracticeStep { isPracticing = true; lastResult = nil }
        if !pipelineLoaded {
            DiagnosticLog.log(.app, "begin: models not loaded in this process yet, preparing first")
            let coldReload = modelsOnDisk
            if coldReload {
                isReloadingForDictation = true
                OverlayPresenter.shared.update(controller: self)
            }
            await prepare()
            if coldReload {
                isReloadingForDictation = false
                OverlayPresenter.shared.update(controller: self)
            }
            // The session may have been released (in hold/hybrid-hold) or stopped while the models were loading;
            // latched sessions (Toggle, Hybrid tap, or Floating Pill) stay armed until explicitly stopped.
            guard pipelineLoaded, dictationTriggerMachine.isSessionActive else {
                isPracticing = false
                if !pipelineLoaded { resetTriggerSessions() }
                return
            }
        }
        // The session may have been released or stopped before the microphone even opened.
        guard dictationTriggerMachine.isSessionActive else {
            isPracticing = false
            return
        }
        let shouldAttemptLiveStream = liveTextStreamingEnabled
            && outputMode == .paste
            && !isPracticing
            && pendingRewriteSelection == nil
        if shouldAttemptLiveStream && (isSelfFrontmost || NSApp.isActive) && !hasFocusedOwnTextInput {
            await restoreTargetApplicationIfNeeded()
            guard !Task.isCancelled, dictationTriggerMachine.isSessionActive else {
                isPracticing = false
                return
            }
        }
        _ = liveStreamSession.begin(
            enabled: shouldAttemptLiveStream,
            outputMode: outputMode,
            isVoiceRewrite: pendingRewriteSelection != nil,
            isPracticing: isPracticing,
            smartSpacingAndCasing: smartSpacingAndCasing,
            hasFocusedOwnTextInput: hasFocusedOwnTextInput,
            onBailOut: { [weak self] in
                self?.hotkeyMonitor?.onUserInputActivity = nil
            }
        )
        let useLiveStreaming = liveStreamSession.isActivelyStreaming
        if useLiveStreaming {
            hotkeyMonitor?.onUserInputActivity = { [weak self] in
                MainActor.assumeIsolated {
                    self?.liveStreamSession.bailOut(reason: "user input")
                }
            }
        } else {
            hotkeyMonitor?.onUserInputActivity = nil
        }
        do {
            try await pipeline.start(liveStreaming: useLiveStreaming)
            guard !Task.isCancelled else {
                isPracticing = false
                detachAndResetLiveStream()
                resetTriggerSessions()
                return
            }
            // The session may have ended while the microphone was opening; never leave an ended session recording.
            if !dictationTriggerMachine.isSessionActive {
                DiagnosticLog.log(.app, "session ended while the microphone was opening")
                await finishRecording()
            }
        } catch is CancellationError {
            isPracticing = false
            detachAndResetLiveStream()
            resetTriggerSessions()
            DiagnosticLog.log(.app, "begin cancelled")
        } catch {
            isPracticing = false
            detachAndResetLiveStream()
            resetTriggerSessions()
            DiagnosticLog.log(.app, "begin failed: \(DiagnosticLog.describe(error))")
            errorMessage = AppController.localizedMessage(for: error)
            status = .error
        }
    }

    func finishRecording() async {
        if pendingRewriteSelection != nil {
            await finishRewriteRecording()
            return
        }
        if pendingVoiceAnnotation != nil {
            await finishVoiceAnnotationRecording()
            return
        }
        if pendingQuillDictation != nil {
            await finishQuillDictation()
            return
        }
        lastError = nil
        liveStreamSession.pausePendingLiveUpdates()
        let speakingDuration = currentSpeakingDuration()
        do {
            let result = try await pipeline.stop()
            hotkeyMonitor?.onUserInputActivity = nil
            errorMessage = nil
            cleanupNotice = result.cleanupFailure
            languageRoutingNotice = AppController.localizedRoutingNotice(for: result)
            // A tap or a no-op produces an empty result: nothing to paste, nothing to report, and the practice stays open.
            guard !result.final.isEmpty else {
                liveStreamSession.cancel()
                DiagnosticLog.log(.app, "finish: nothing to insert")
                return
            }
            lastResult = result
            cleanupDuration = result.cleanupDuration
            if isPracticing {
                isPracticing = false
                liveStreamSession.reset()
            } else {
                history.record(
                    result.final,
                    raw: result.raw,
                    cleanupModel: result.cleanupModelUsed,
                    isRaw: result.cleanupModelUsed == nil && result.routingOutcome?.isCohereHandled != true,
                    cleanupSkippedReason: result.cleanupSkippedReason
                )
                recordDictationStats(text: result.final, speakingDuration: speakingDuration)
                recordDictationLog(for: result)
                let outcome = liveStreamSession.finish(finalText: result.final, dictionary: dictionary.entries)
                switch outcome {
                case .appliedInPlace(let appName):
                    lastInserted = result.final
                    OverlayPresenter.shared.showPasted(
                        text: result.final,
                        appName: appName,
                        seconds: result.cleanupDuration,
                        verb: String(localized: "Typed", comment: "Overlay label after a dictation was live-streamed directly into the frontmost app.")
                    )
                case .useStandardInsertion:
                    deliver(result.final, seconds: result.cleanupDuration)
                case .bailedOutCopyFallback(let reason):
                    DiagnosticLog.log(.insert, "live stream finished with clipboard fallback (\(reason))")
                    lastInserted = result.final
                    TextInserter.copyOnly(result.final)
                    let message = String(localized: "Live typing paused — full text copied", comment: "Overlay notice shown when live in-field streaming paused after focus change or user input and copied the complete transcript to the clipboard.")
                    notice = message
                    OverlayPresenter.shared.showPasted(
                        text: result.final,
                        appName: nil,
                        seconds: result.cleanupDuration,
                        verb: message
                    )
                }
            }
        } catch is CancellationError {
            isPracticing = false
            detachAndResetLiveStream()
            DiagnosticLog.log(.app, "finish cancelled")
        } catch {
            detachAndResetLiveStream()
            DiagnosticLog.log(.app, "finish failed: \(DiagnosticLog.describe(error))")
            errorMessage = AppController.localizedMessage(for: error)
            status = .error
        }
    }

    /// Manually stops an active dictation from the menu bar, resetting any stuck shortcut state.
    func stopDictation() {
        guard isDictating else { return }
        let wasListening = status == .listening
        DiagnosticLog.log(.app, "manual stop requested while \(status)")
        isPracticing = false
        pendingRewriteSelection = nil
        cancelPendingVoiceAnnotationIfActive()
        cancelPendingQuillDictationIfActive()
        hotkeyMonitor?.onUserInputActivity = nil
        if wasListening {
            liveStreamSession.cancel()
        } else {
            liveStreamSession.reset()
        }
        hotkeyMonitor?.reset()
        hotkeyTrigger.reset()
        alternateTrigger.reset()
        rewriteTrigger.reset()
        resetTriggerSessions()
        let activeFlow = flowTask
        activeFlow?.cancel()
        if wasListening {
            status = .idle
            // Run immediately rather than queuing behind a stuck flowTask, while still serializing future starts after cancel().
            flowTask = Task { @MainActor in
                await self.pipeline.cancel()
            }
        }
        OverlayPresenter.shared.dismiss()
    }

    /// Esc while listening: throw the recording away instead of transcribing it.
    func cancelDictation() {
        guard status == .listening else { return }
        resetTriggerSessions()
        enqueueFlow { await self.cancelListening() }
    }

    private var isSelfFrontmost: Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
    }

    private var hasFocusedOwnTextInput: Bool {
        NSApp.keyWindow?.firstResponder is NSText
    }

    /// True when a visible standalone Corvanib workspace window (Conspiracy, Talon, Quill, Settings,
    /// Onboarding) is currently focused, rather than a transient menu bar popover or floating panel.
    private var hasFocusedOwnWorkspaceWindow: Bool {
        let candidates = [NSApp.keyWindow, NSApp.mainWindow].compactMap { $0 }
        return candidates.contains { window in
            window.isVisible
                && window !== menuBarWindow
                && !(window is NSPanel)
                && window.styleMask.contains(.titled)
        }
    }

    func closeMenuBarWindowIfOpen() {
        MenuBarController.shared.dismiss()
    }

    /// Dismisses the non-activating menu bar popover and clears the status item highlight
    /// without altering focus on any open workspace window.
    func dismissMenuBarWindowIfOpen() {
        MenuBarController.shared.dismiss()
    }

    /// Yields activation back to the app the user was last working in when Corvanib is active without a focused workspace or text field.
    func restoreTargetApplicationNow() {
        if hasFocusedOwnWorkspaceWindow || hasFocusedOwnTextInput {
            dismissMenuBarWindowIfOpen()
            return
        }
        closeMenuBarWindowIfOpen()
        guard isSelfFrontmost || NSApp.isActive else { return }
        if let target = lastTargetApplication, !target.isTerminated {
            NSApp.yieldActivation(to: target)
            target.activate()
        } else {
            NSApp.deactivate()
        }
    }

    /// Hands activation back to the last external app and waits until it is actually frontmost so ⌘V lands in its text field.
    private func restoreTargetApplicationIfNeeded() async {
        closeMenuBarWindowIfOpen()
        guard isSelfFrontmost || NSApp.isActive else { return }
        guard let target = lastTargetApplication, !target.isTerminated else {
            NSApp.deactivate()
            try? await Task.sleep(for: .milliseconds(150))
            return
        }
        NSApp.yieldActivation(to: target)
        target.activate()
        let deadline = ContinuousClock.now + .milliseconds(350)
        while ContinuousClock.now < deadline {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier {
                break
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        // Brief settle so the target app's responder chain finishes restoring first-responder focus.
        try? await Task.sleep(for: .milliseconds(50))
    }

    /// Starts or finishes a dictation when triggered directly from an interactive overlay control.
    func toggleDictationFromOverlay() {
        DiagnosticLog.log(.app, "overlay toggle requested · status \(status) · selfFrontmost \(isSelfFrontmost)")
        switch status {
        case .idle, .error:
            restoreTargetApplicationNow()
            dictationTriggerMachine.beginExternalSession()
            syncTriggerState()
            enqueueFlow { await self.beginRecording() }
        case .listening:
            resetTriggerSessions()
            enqueueFlow { await self.finishRecording() }
        case .preparing, .transcribing, .tidying, .rewriting:
            break
        }
    }

    /// Discards an active dictation or cancels an in-flight cold reload from an interactive overlay control.
    func cancelDictationFromOverlay() {
        switch status {
        case .listening:
            cancelDictation()
        case .transcribing, .tidying, .rewriting:
            stopDictation()
        case .preparing where isReloadingForDictation:
            resetTriggerSessions()
            cancelPreparing()
            OverlayPresenter.shared.dismiss()
        default:
            break
        }
    }

    func resetFloaterPosition() {
        OverlayPresenter.shared.resetFloaterPosition()
        hasCustomFloaterPosition = false
    }

    func openSettingsWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let openSettingsHandler {
            DockPresence.retain(.settings)
            openSettingsHandler()
        } else if NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) {
            DockPresence.retain(.settings)
        }
    }

    func openSyncSettings() {
        requestedSettingsTab = .labs
        requestedGitSyncFocus = true
        openSettingsWindow()
    }

    private func configureGitSync() {
        gitSync.isBusyProvider = { [weak self] in
            guard let self else { return false }
            return self.murderMode.isRecording
                || self.quill.isDictating
                || self.quill.isTidyingMarkdown
                || self.isDictating
        }
        gitSync.isActivelyRecordingProvider = { [weak self] in
            guard let self else { return false }
            return self.murderMode.isRecording
                || self.quill.isDictating
                || self.status == .listening
        }
        gitSync.flushPendingLocalSaves = { [weak self] in
            self?.quill.flushPendingSave()
        }
        gitSync.reloadSections = { [weak self] sections in
            guard let self else { return }
            if sections.contains(.notes) {
                await self.quill.reloadFromDisk()
            }
            if sections.contains(.meetings) {
                await self.murderMode.reloadFromDisk()
            }
        }
        gitSync.applyNotesDirectory = { [weak self] url in
            self?.quill.setNotesDirectory(url)
        }
        gitSync.applyMeetingsDirectory = { [weak self] url in
            self?.murderMode.setMeetingsDirectory(url)
        }
        gitSync.currentNotesDirectoryProvider = { [weak self] in
            guard let store = self?.quill.store else {
                let fallback = NoteStore()
                return (fallback.directory, fallback.isUsingCustomDirectory)
            }
            return (store.directory, store.isUsingCustomDirectory)
        }
        gitSync.currentMeetingsDirectoryProvider = { [weak self] in
            guard let store = self?.murderMode.store else {
                let fallback = MeetingStore()
                return (fallback.directory, fallback.isUsingCustomDirectory)
            }
            return (store.directory, store.isUsingCustomDirectory)
        }
        gitSync.openNoteInQuillHandler = { [weak self] noteID, fileURL in
            guard let self else { return }
            guard self.quillEnabled else {
                NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                return
            }
            self.openQuill()
            if let noteID {
                self.quill.openNote(id: noteID, fallbackURL: fileURL)
            } else {
                self.quill.openNote(at: fileURL)
            }
        }
        gitSync.openSyncSettingsHandler = { [weak self] in
            self?.openSyncSettings()
        }

        murderMode.$recordingState
            .dropFirst()
            .sink { [weak self] state in
                switch state {
                case .idle, .error:
                    Task { @MainActor [weak self] in
                        self?.gitSync.notifyActivityStateChanged()
                    }
                case .preparing, .recording, .paused, .finalizing:
                    break
                }
            }
            .store(in: &gitSyncCancellables)

        quill.$dictationPhase
            .dropFirst()
            .sink { [weak self] phase in
                guard phase == .idle else { return }
                Task { @MainActor [weak self] in
                    self?.gitSync.notifyActivityStateChanged()
                }
            }
            .store(in: &gitSyncCancellables)

        quill.$isTidyingMarkdown
            .dropFirst()
            .sink { [weak self] tidying in
                guard !tidying else { return }
                Task { @MainActor [weak self] in
                    self?.gitSync.notifyActivityStateChanged()
                }
            }
            .store(in: &gitSyncCancellables)

        gitSync.startIfEnabled()
    }

    func openMurderMode() {
        guard conspiracyEnabled || murderMode.isRecording else { return }
        dismissMenuBarWindowIfOpen()
        MurderModeWindowPresenter.shared.show(controller: self)
    }

    func startMurderModeMeeting() {
        guard conspiracyEnabled || murderMode.isRecording else { return }
        dismissMenuBarWindowIfOpen()
        cancelQuillDictationIfActive()
        MurderModeWindowPresenter.shared.show(controller: self)
        // Wait one run-loop turn so the window is visible before the pixel-art crow flock sweeps across it.
        DispatchQueue.main.async { [weak self] in
            self?.murderMode.startMeeting()
        }
    }

    func toggleMurderMode() {
        guard conspiracyEnabled || murderMode.isRecording else { return }
        dismissMenuBarWindowIfOpen()
        MurderModeWindowPresenter.shared.toggle(controller: self)
    }

    var isCustomScreenshotSaveDirectory: Bool {
        screenshotSaveDirectory.standardizedFileURL != AppStorage.shared.defaultScreenshotsDirectory().standardizedFileURL
    }

    func triggerScreenshotCapture(mode: ScreenshotCaptureMode = .region, fromMenu: Bool = false) {
        guard talonEnabled else { return }
        if fromMenu {
            dismissMenuBarWindowIfOpen()
        }
        onScreenshotCaptureRequested?(mode, fromMenu)
    }

    func chooseScreenshotSaveDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = screenshotSaveDirectory
        panel.prompt = String(localized: "Choose", comment: "Confirm button in the folder picker for choosing where screenshots are saved.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        screenshotSaveDirectory = url
    }

    func resetScreenshotSaveDirectory() {
        screenshotSaveDirectory = AppStorage.shared.defaultScreenshotsDirectory()
    }

    func cancelActiveFlowForVoiceAnnotation() {
        flowTask?.cancel()
    }

    func beginVoiceAnnotationOverlaySuppression() {
        isSuppressingOverlayForVoiceAnnotation = true
        voiceAnnotationErrorConsumed = false
    }

    func clearVoiceAnnotationOverlaySuppression() {
        isSuppressingOverlayForVoiceAnnotation = false
        voiceAnnotationErrorConsumed = false
    }

    func resetPipelineErrorSuppression() {
        ignoreNextPipelineError = false
    }

    func bumpStorageRevision() {
        storageRevision += 1
    }

    func onMurderModeRecordingEnded() {
        scheduleIdleUnload()
    }

    /// Routes menu-bar Quit through `NSApplication.terminate` so `applicationShouldTerminate` guards active recordings.
    func requestQuit() {
        NSApplication.shared.terminate(nil)
    }

    /// Prompts before quitting (whether via ⌘Q, Dock menu, App menu, or Menu Bar) if a Murder Mode meeting is recording.
    func handleApplicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard murderMode.isRecording else { return .terminateNow }
        guard !isTerminatingAfterMeetingSave else { return .terminateLater }
        closeMenuBarWindowIfOpen()
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "A Conspiracy meeting is still recording", comment: "Alert title when quitting Corvanib while a meeting is being recorded.")
        alert.informativeText = String(localized: "Save your Markdown transcript before quitting, or keep recording in the background.", comment: "Alert body when quitting Corvanib while a meeting is being recorded.")
        alert.addButton(withTitle: String(localized: "Stop & Save", comment: "Primary button to save the active meeting and quit Corvanib."))
        alert.addButton(withTitle: String(localized: "Cancel", comment: "Button to cancel quitting and keep recording."))
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            isTerminatingAfterMeetingSave = true
            Task { @MainActor in
                await self.murderMode.stopAndSaveForTermination()
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
        return .terminateCancel
    }

    private func cancelListening() async {
        DiagnosticLog.log(.app, "Esc pressed while listening")
        isPracticing = false
        pendingRewriteSelection = nil
        cancelPendingVoiceAnnotationIfActive()
        cancelPendingQuillDictationIfActive()
        hotkeyMonitor?.onUserInputActivity = nil
        liveStreamSession.cancel()
        resetTriggerSessions()
        await pipeline.cancel()
        OverlayPresenter.shared.dismiss()
    }

    func pasteLastDictation(fromMenu: Bool = false) {
        guard let text = lastInserted, !text.isEmpty else { return }
        if fromMenu { pasteFromMenu(text) } else { deliver(text, seconds: nil) }
    }

    /// Puts an earlier dictation on the clipboard without pasting it or moving it in the history.
    func copy(_ entry: DictationHistoryEntry) { TextInserter.copyOnly(entry.text) }

    /// Puts what was said before clean-up on the clipboard, for when clean-up changed too much.
    func copyRaw(_ entry: DictationHistoryEntry) { TextInserter.copyOnly(entry.raw ?? entry.text) }

    /// Pastes an earlier dictation into the app that was frontmost before the menu opened, without adding a second history entry.
    func paste(_ entry: DictationHistoryEntry) { pasteFromMenu(entry.text) }

    /// Closes any open menu and hands activation back to the last external app before pasting.
    func pasteFromMenu(_ text: String, seconds: Double? = nil) {
        closeMenuBarWindowIfOpen()
        Task { @MainActor in
            let neededRestore = isSelfFrontmost || NSApp.isActive
            if neededRestore {
                await restoreTargetApplicationIfNeeded()
            } else {
                // Allow a non-activating context menu to finish tearing down before posting ⌘V.
                try? await Task.sleep(for: .milliseconds(50))
            }
            deliverNow(text, seconds: seconds)
        }
    }

    func clearHistory() {
        history.clear()
        // Forgetting history also drops the last dictation references shown in the menu and quick-add sheet.
        lastInserted = nil
        lastResult = nil
        cleanupDuration = nil
        cleanupNotice = nil
        languageRoutingNotice = nil
    }

    func deliver(_ text: String, seconds: Double?, adjustForContext: Bool = true, pasteVerb: String? = nil) {
        lastInserted = text
        guard outputMode == .paste else {
            TextInserter.copyOnly(text)
            OverlayPresenter.shared.showPasted(text: text, appName: nil, seconds: seconds,
                                              verb: String(localized: "Copied to clipboard", comment: "Overlay label after a dictation was copied instead of pasted."))
            return
        }
        if (isSelfFrontmost || NSApp.isActive) && !hasFocusedOwnTextInput {
            DiagnosticLog.log(.insert, "self was frontmost before paste; restoring target app")
            Task { @MainActor in
                await restoreTargetApplicationIfNeeded()
                deliverNow(text, seconds: seconds, adjustForContext: adjustForContext, pasteVerb: pasteVerb)
            }
            return
        }
        deliverNow(text, seconds: seconds, adjustForContext: adjustForContext, pasteVerb: pasteVerb)
    }

    private func deliverNow(_ text: String, seconds: Double?, adjustForContext: Bool = true, pasteVerb: String? = nil) {
        lastInserted = text
        guard outputMode == .paste else {
            TextInserter.copyOnly(text)
            OverlayPresenter.shared.showPasted(text: text, appName: nil, seconds: seconds,
                                              verb: String(localized: "Copied to clipboard", comment: "Overlay label after a dictation was copied instead of pasted."))
            return
        }
        let frontmost = NSWorkspace.shared.frontmostApplication
        let app = frontmost?.localizedName
        DiagnosticLog.log(.insert, "delivering · selfFrontmost \(frontmost?.processIdentifier == ProcessInfo.processInfo.processIdentifier)")
        let textToInsert: String
        if adjustForContext && smartSpacingAndCasing, let context = TextContextReader.readContext() {
            textToInsert = TextContextAdjuster.adjust(text, context: context, dictionary: dictionary.entries)
        } else {
            textToInsert = text
        }
        guard TextInserter.insert(textToInsert) else {
            DiagnosticLog.log(.insert, "no insertion route worked; text left on the clipboard")
            // Nothing could be posted: leave the text on the clipboard so the user can paste it themselves.
            TextInserter.copyOnly(text)
            let failure = DictationError(.other, String(localized: "Couldn't paste — text copied to clipboard", comment: "Error shown when Corvanib could not paste the text and left it on the clipboard instead."))
            errorMessage = failure.message
            lastError = failure
            status = .error
            return
        }
        OverlayPresenter.shared.showPasted(text: text, appName: app, seconds: seconds,
                                          verb: pasteVerb ?? String(localized: "Pasted", comment: "Overlay label after a dictation was pasted into the frontmost app."))
    }

    // MARK: Voice Rewrite bridge helpers

    func disableLiveStreamForRewrite() {
        detachAndResetLiveStream()
    }

    private func detachAndResetLiveStream() {
        hotkeyMonitor?.onUserInputActivity = nil
        liveStreamSession.reset()
    }

    private func configureDockHelpers() {
        let manager = DockHelperManager.shared
        manager.startServerIfNeeded()
        manager.onFocusSection = { [weak self] section, sourceApp in
            guard let self else { return }
            switch section {
            case .conspiracy:
                guard self.conspiracyEnabled || self.murderMode.isRecording else { return }
                MurderModeWindowPresenter.shared.focus(controller: self, from: sourceApp)
            case .talon:
                guard self.talonEnabled else { return }
                self.screenshotSession.focusEditor(from: sourceApp)
            case .quill:
                guard self.quillEnabled else { return }
                QuillWindowPresenter.shared.focus(controller: self, from: sourceApp)
            }
            self.dismissMenuBarWindowIfOpen()
        }
        manager.onCloseSection = { [weak self] section in
            guard let self else { return }
            switch section {
            case .conspiracy:
                MurderModeWindowPresenter.shared.close()
            case .talon:
                self.screenshotSession.closeEditor()
            case .quill:
                QuillWindowPresenter.shared.close()
            }
        }
        manager.onNewQuillNote = { [weak self] sourceApp in
            guard let self, self.quillEnabled else { return }
            QuillWindowPresenter.shared.show(controller: self, from: sourceApp)
            self.dismissMenuBarWindowIfOpen()
            DispatchQueue.main.async { [weak self] in
                self?.quill.createNewNote(focusEditorAfterCreate: true)
            }
        }
        manager.onHelperLaunchFailed = { section in
            DockPresence.handleHelperLaunchFailure(section)
        }
    }

    private func handleActivatedApplication(_ app: NSRunningApplication) {
        if app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
           !DockHelperManager.shared.isHelperApplication(app) {
            lastTargetApplication = app
        }
        if liveStreamSession.isActivelyStreaming,
           let targetPID = liveStreamSession.targetPID,
           app.processIdentifier != targetPID {
            liveStreamSession.bailOut(reason: "switched application")
        }
    }

    func clearTransientMessages() { errorMessage = nil; lastError = nil; notice = nil; languageRoutingNotice = nil }
    func clearLastError() { lastError = nil }
    func clearErrorMessage() { errorMessage = nil }
    func setReloadingForDictation(_ active: Bool) {
        isReloadingForDictation = active
        if !isInAppOverlaySuppressed {
            OverlayPresenter.shared.update(controller: self)
        }
    }
    func presentRewriteError(_ error: Error) {
        lastError = error as? DictationError
        errorMessage = AppController.localizedMessage(for: error)
        status = .error
    }
    func recordCompletedResult(_ result: DictationResult) {
        lastResult = result
        cleanupDuration = result.cleanupDuration
        cleanupNotice = result.cleanupFailure
        languageRoutingNotice = nil
        history.record(result.final, raw: result.raw)
    }

    // MARK: Models and storage

    var modelsOnDisk: Bool { speechModel.isInstalled && (!cleanupEnabled || cleanupModel.isInstalled) }

    /// Unloads the clean-up model when disabled, or prepares it when re-enabled on a ready speech install.
    private func applyCleanupEnabled(_ enabled: Bool) async {
        await pipeline.setCleanupEnabled(enabled)
        guard enabled == cleanupEnabled else { return }
        if enabled {
            if speechModel.isInstalled { await prepare() }
        } else if await pipeline.isSpeechLoaded {
            pipelineLoaded = true
            if !modelsReady {
                modelsReady = true
                UserDefaults.standard.set(true, forKey: "modelsReady")
            }
            scheduleIdleUnload()
        } else if speechModel.isInstalled && !modelsReady && !modelsSkipped {
            modelsReady = true
            UserDefaults.standard.set(true, forKey: "modelsReady")
        }
    }

    /// Starts (or restarts) the idle countdown; does nothing unless the models are loaded and the user chose a timeout.
    private func scheduleIdleUnload() {
        idleUnloadTask?.cancel(); idleUnloadTask = nil
        guard let interval = idleUnload.interval, pipelineLoaded, !murderMode.isRecording, pendingQuillDictation == nil, !quill.isDictating, status == .idle || status == .error else { return }
        idleUnloadTask = Task { [weak self] in
            try? await Task.sleep(for: interval)
            guard !Task.isCancelled, let self else { return }
            self.enqueueFlow { await self.unloadModels(reason: "idle \(self.idleUnload.rawValue) min") }
        }
    }

    /// Frees the models from memory. They stay on disk (`modelsReady` is untouched), so the next dictation reloads them
    /// through the `!pipelineLoaded` branch of `beginRecording()`. Runs on the flow chain so it cannot interleave with a press.
    private func unloadModels(reason: String) async {
        guard pipelineLoaded, !isPreparing, !murderMode.isRecording, pendingVoiceAnnotation == nil, pendingQuillDictation == nil, !quill.isDictating, !heldHotkey, !rewriteTrigger.isActive, !dictationTriggerMachine.isSessionActive, !rewriteTriggerMachine.isSessionActive, !quillTriggerMachine.isSessionActive, status == .idle || status == .error else { return }
        if await pipeline.unloadIfIdle(reason: reason) { pipelineLoaded = false }
    }

    private func observeMemoryPressure() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            guard let event = source?.data else { return }
            Task { @MainActor in
                DiagnosticLog.log(.app, "memory pressure \(event.contains(.critical) ? "critical" : "warning") · \(DiagnosticLog.memory())")
                // Only a critical level is worth a cold reload; warnings are logged and left alone.
                guard event.contains(.critical), let self else { return }
                self.enqueueFlow { await self.unloadModels(reason: "memory pressure") }
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    /// Switches the clean-up model without downloading it; used while onboarding, where the download is its own step.
    func chooseCleanupModel(_ model: CleanupModel) async {
        guard !isPreparing, model != cleanupModel else { return }
        DiagnosticLog.log(.models, "app: clean-up model changed to \(model.shortName)")
        UserDefaults.standard.set(model.rawValue, forKey: "cleanupModel")
        cleanupModel = model
        await pipeline.setCleanupModel(model)
        if cleanupEnabled {
            pipelineLoaded = false
            if !model.isInstalled { markModelsNotReady() }
        }
        storageRevision += 1
    }

    /// Switches the clean-up model and loads it, downloading it first if needed.
    func selectCleanupModel(_ model: CleanupModel) async {
        guard !isPreparing else { return }
        await chooseCleanupModel(model)
        if cleanupEnabled && !pipelineLoaded {
            await prepare()
        } else if !cleanupEnabled && !model.isInstalled {
            await downloadCleanupModel()
        }
        storageRevision += 1
    }

    /// Switches the speech model without downloading it; used while onboarding, where the download is its own step.
    func chooseSpeechModel(_ model: SpeechModel) async {
        guard !isPreparing, model != speechModel else { return }
        DiagnosticLog.log(.models, "app: speech model changed to \(model.shortName)")
        UserDefaults.standard.set(model.rawValue, forKey: "speechModel")
        speechModel = model
        await pipeline.setSpeechModel(model)
        pipelineLoaded = false
        if !model.isInstalled { markModelsNotReady() }
        storageRevision += 1
    }

    func selectSpeechModel(_ model: SpeechModel) async {
        guard !isPreparing else { return }
        await chooseSpeechModel(model)
        if !pipelineLoaded { await prepare() }
        storageRevision += 1
    }

    /// Saves the custom clean-up model and prompt, switches to it, and downloads it if needed.
    /// A prompt-only edit takes effect on the next dictation; a different file replaces the old download.
    func saveCustomCleanup(_ model: CustomCleanupModel) async {
        guard !isPreparing, model.isValid else { return }
        let previous = CustomCleanupModel.stored
        let fileChanged = previous?.localURL != model.localURL
        if fileChanged {
            await pipeline.unloadAuxiliaryCleanup(.custom)
            await pipeline.unloadFallbackRewriter(ifMatching: .custom)
            if cleanupModel == .custom { await pipeline.unloadCleanup() }
        }
        CustomCleanupModel.store(model)
        customCleanup = model
        if fileChanged, let previous {
            let oldPart = ModelDownloader.partURL(for: previous.localURL)
            try? FileManager.default.removeItem(at: previous.localURL)
            try? FileManager.default.removeItem(at: oldPart)
            try? FileManager.default.removeItem(at: ModelDownloader.etagURL(for: oldPart))
        }
        if fileChanged && cleanupModel == .custom {
            await pipeline.setCleanupModel(.custom, reload: true)
            if cleanupEnabled {
                pipelineLoaded = false
                if !CleanupModel.custom.isInstalled { markModelsNotReady() }
            }
        }
        await selectCleanupModel(.custom)
    }

    func removeSpeechModel(_ model: SpeechModel) async {
        guard !isPreparing else { return }
        if model == speechModel {
            await pipeline.unloadSpeech()
            pipelineLoaded = false
            markModelsNotReady()
        }
        do { try ModelStorage.remove(model) } catch { errorMessage = error.localizedDescription; modelErrorMessage = error.localizedDescription }
        storageRevision += 1
    }

    func removeCleanupModel(_ model: CleanupModel) async {
        guard !isPreparing else { return }
        await pipeline.unloadAuxiliaryCleanup(model)
        if model == cleanupModel {
            await pipeline.unloadCleanup()
            if cleanupEnabled {
                pipelineLoaded = false
                markModelsNotReady()
            }
        } else {
            await pipeline.unloadFallbackRewriter(ifMatching: model)
        }
        do { try ModelStorage.remove(model) } catch { errorMessage = error.localizedDescription; modelErrorMessage = error.localizedDescription }
        storageRevision += 1
    }

    private func markModelsNotReady() {
        modelsReady = false
        UserDefaults.standard.set(false, forKey: "modelsReady")
    }

    // MARK: Launch at login

    var launchAtLogin: Bool { SMAppService.mainApp.status == .enabled }

    func setLaunchAtLogin(_ enabled: Bool) {
        do { if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
        catch { errorMessage = String(localized: "Launch at login: \(error.localizedDescription)", comment: "Error shown when turning launch at login on or off failed. The placeholder is the system's own reason.") }
        objectWillChange.send()
    }

    /// Returns how long the sound plays, so muting can wait for it.
    @discardableResult
    private func tick(_ name: String) -> TimeInterval {
        guard playSounds, let sound = NSSound(named: NSSound.Name(name)) else { return 0 }
        sound.volume = 0.35
        sound.play()
        return sound.duration
    }

    private func muteOutput(after delay: TimeInterval = 0) {
        guard muteWhileListening else { return }
        muteTask?.cancel()
        muteTask = Task {
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, status == .listening, muteWhileListening else { return }
            outputMuter.mute()
        }
    }

    /// llama.cpp tears its Metal device down in a static destructor during `exit()`, and aborts if a model or context
    /// still holds GPU buffers then. Free them first; the wait is bounded so a clean-up mid-run cannot hang the quit.
    private func freeCleanupModelBeforeExit() {
        let done = DispatchSemaphore(value: 0)
        let pipeline = pipeline
        Task.detached { await pipeline.unloadCleanup(); done.signal() }
        if done.wait(timeout: .now() + 3) == .timedOut { DiagnosticLog.log(.app, "quit: clean-up model still busy, exiting anyway") }
    }

    private func restoreOutput() {
        muteTask?.cancel()
        muteTask = nil
        outputMuter.restore()
    }

    func toggleRecording() async {
        switch status {
        case .listening:
            resetTriggerSessions()
            await finishRecording()
        case .idle, .error:
            dictationTriggerMachine.beginExternalSession()
            syncTriggerState()
            await beginRecording()
        // A press mid-transition must not corrupt the flow; the next press lands once the pipeline is settled.
        case .preparing, .transcribing, .tidying, .rewriting: break
        }
    }

    func finishOnboarding() { UserDefaults.standard.set(true, forKey: "onboardingFinished") }

    /// True when the user chose "Skip for now" on the models step and has not downloaded them since.
    var modelsSkipped: Bool { UserDefaults.standard.bool(forKey: "modelsSkipped") }
    func skipModels() { UserDefaults.standard.set(true, forKey: "modelsSkipped") }

    func relaunch() {
        UserDefaults.standard.set(true, forKey: "corvanibRelaunchAfterInputGrant")
        UserDefaults.standard.set(3, forKey: "onboardingStep")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-n", Bundle.main.bundleURL.path]
        try? process.run()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
    }

    func refreshInputDevices() {
        let devices = AudioDevices.inputDevices()
        if devices != inputDevices { inputDevices = devices }
    }

    private func devicesChanged() {
        refreshInputDevices()
        if microphoneMeter.isRunning { startMicrophoneMeter() }
    }
    func openMicrophoneMeter() { if microphoneGranted { startMicrophoneMeter() } }

    func stopMicrophoneMeter() {
        microphoneMeter.stop { [weak self] level in self?.microphoneLevelMeter.update(level) }
    }

    private func startMicrophoneMeter() {
        microphoneMeter.start(
            preferredDeviceUID: preferredInputDeviceUID,
            inputDevices: inputDevices,
            onDeviceName: { [weak self] name in self?.inputDeviceName = name },
            onLevel: { [weak self] level in self?.microphoneLevelMeter.update(level) }
        )
    }

    private func subscribeToPipeline() {
        stateTask = Task {
            let stream = await pipeline.state
            for await state in stream {
                switch state {
                case .idle:
                    let wasListening = status == .listening
                    ignoreNextPipelineError = false
                    if pendingVoiceAnnotation == nil {
                        clearVoiceAnnotationOverlaySuppression()
                    }
                    if pendingQuillDictation == nil {
                        clearQuillOverlaySuppression()
                    }
                    status = .idle
                    if wasListening { resetTriggerSessions() }
                case .preparing:
                    ignoreNextPipelineError = false
                    status = .preparing
                case .listening:
                    ignoreNextPipelineError = false
                    listeningStartedAt = Date()
                    let staleCancelledVoice = (isSuppressingOverlayForVoiceAnnotation && pendingVoiceAnnotation == nil)
                        || (isSuppressingOverlayForQuill && pendingQuillDictation == nil)
                    status = .listening
                    if !staleCancelledVoice {
                        muteOutput(after: tick("Tink"))
                    }
                case .transcribing:
                    ignoreNextPipelineError = false
                    let staleCancelledVoice = (isSuppressingOverlayForVoiceAnnotation && pendingVoiceAnnotation == nil)
                        || (isSuppressingOverlayForQuill && pendingQuillDictation == nil)
                    status = .transcribing
                    if !staleCancelledVoice {
                        tick("Pop")
                    }
                case .tidying:
                    ignoreNextPipelineError = false
                    status = .tidying
                case .rewriting:
                    ignoreNextPipelineError = false
                    status = .rewriting
                case .error(let error):
                    if ignoreNextPipelineError {
                        // The download the user cancelled reports itself as an error; it is not one.
                        ignoreNextPipelineError = false
                        status = .idle
                    } else if isVoiceAnnotationOverlaySuppressed {
                        // Voice annotation surfaces failures directly inside the Screenshot Editor.
                        if pendingVoiceAnnotation != nil {
                            voiceAnnotationErrorConsumed = true
                        } else {
                            clearVoiceAnnotationOverlaySuppression()
                        }
                        detachAndResetLiveStream()
                        resetTriggerSessions()
                        status = .idle
                    } else if isQuillOverlaySuppressed {
                        // Quill surfaces dictation failures directly inside its workspace toast.
                        if pendingQuillDictation != nil {
                            quillDictationErrorConsumed = true
                        } else {
                            clearQuillOverlaySuppression()
                        }
                        detachAndResetLiveStream()
                        resetTriggerSessions()
                        quillTriggerMachine.reset()
                        status = .idle
                    } else {
                        detachAndResetLiveStream()
                        resetTriggerSessions()
                        lastError = error
                        errorMessage = AppController.localizedMessage(for: error)
                        status = .error
                    }
                }
            }
        }
        levelTask = Task {
            let stream = await pipeline.audioLevel
            for await level in stream { audioLevelMeter.update(level) }
        }
        partialTranscriptTask = Task {
            let stream = await pipeline.partialTranscriptStream
            for await partial in stream { liveTranscript = partial }
        }
        liveTranscriptTask = Task {
            let stream = await pipeline.liveTranscriptStream
            for await update in stream {
                if pendingQuillDictation != nil {
                    handleQuillLiveTranscriptUpdate(update)
                    continue
                }
                guard status == .listening, pendingRewriteSelection == nil, pendingVoiceAnnotation == nil else { continue }
                liveStreamSession.apply(update, dictionary: dictionary.entries)
            }
        }
        progressTask = Task {
            let stream = await pipeline.progress
            for await progress in stream {
                prepareDescription = progress.phase
                prepareTarget = progress.target
                prepareStage = progress.stage
                prepareFraction = progress.fractionCompleted
            }
        }
        eventsTask = Task {
            let stream = await pipeline.events
            for await event in stream {
                switch event {
                case .maxDurationReached:
                    DiagnosticLog.log(.app, "maximum recording length reached; finishing")
                    // The recording hit its length limit: finish it rather than lose what was said.
                    let minutes = max(1, Int(activeMaximumDuration / 60))
                    let limit = String(localized: "Reached the \(minutes)-minute limit", comment: "Notice shown when a recording hit Corvanib's maximum length and was stopped automatically.")
                    notice = limit
                    if pendingQuillDictation != nil {
                        quillTriggerMachine.reset()
                        enqueueFlow { await self.finishQuillDictation() }
                        continue
                    }
                    OverlayPresenter.shared.announce(limit)
                    resetTriggerSessions()
                    enqueueFlow { await self.finishRecording() }
                }
            }
        }
    }
}

extension SpeechTranscriptMode {
    var localizedLabel: String {
        switch self {
        case .verbatim: String(localized: "Verbatim", comment: "Cohere transcript mode that keeps filler words and repetitions as spoken.")
        case .clean: String(localized: "Clean", comment: "Cohere transcript mode that removes filler words and repetitions during transcription.")
        }
    }
}

extension SpeechLanguage {
    var localizedName: String {
        if self == .auto {
            return String(localized: "Automatic", comment: "Language picker option that lets the speech model detect the spoken language.")
        }
        return Locale.current.localizedString(forLanguageCode: rawValue)?.localizedCapitalized ?? englishName
    }
}
