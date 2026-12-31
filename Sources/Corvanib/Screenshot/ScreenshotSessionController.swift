import AppKit
import Combine
import CorvanibCore
import Foundation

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

// MARK: - Persistent Talon Typography Defaults (Host Authoritative)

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

// MARK: - Host-Side Session Controller (Proxies UI to Talon.app over WorkspaceIPC)

@MainActor
final class ScreenshotSessionController: ObservableObject {
    @Published private(set) var hasActiveEditor = false
    @Published private(set) var isCapturing = false

    private weak var voiceBridge: ScreenshotVoiceBridge?
    private let saveDirectoryProvider: () -> URL
    private let corvidSpeciesProvider: () -> String
    private let onEditorVisibilityChanged: @MainActor (Bool) -> Void
    private let onCaptureOverlayPresented: @MainActor () -> Void
    private let onCaptureCompleted: @MainActor (CapturedScreenshot) -> Void
    private let onCaptureExported: @MainActor (CapturedScreenshot, URL?, Bool, Bool, String) -> Void
    private let onOpenSettingsRequested: @MainActor () -> Void

    private var captureCoordinator: ScreenshotCaptureCoordinator?
    private var captureTask: Task<Void, Never>?
    private var capturedByID: [UUID: CapturedScreenshot] = [:]
    private var capturedOrder: [UUID] = []

    private var activeVoiceRequestID: UUID?
    private var audioLevelTask: Task<Void, Never>?
    private var typographyObserverCancellable: AnyCancellable?
    private var isApplyingRemoteTypography = false
    private var hotkeyConsumedDown = false

    init(
        voiceBridge: ScreenshotVoiceBridge,
        saveDirectoryProvider: @escaping () -> URL,
        corvidSpeciesProvider: @escaping () -> String = { "crow" },
        onEditorVisibilityChanged: @escaping @MainActor (Bool) -> Void = { _ in },
        onCaptureOverlayPresented: @escaping @MainActor () -> Void = {},
        onCaptureCompleted: @escaping @MainActor (CapturedScreenshot) -> Void = { _ in },
        onCaptureExported: @escaping @MainActor (CapturedScreenshot, URL?, Bool, Bool, String) -> Void = { _, _, _, _, _ in },
        onOpenSettingsRequested: @escaping @MainActor () -> Void = {}
    ) {
        self.voiceBridge = voiceBridge
        self.saveDirectoryProvider = saveDirectoryProvider
        self.corvidSpeciesProvider = corvidSpeciesProvider
        self.onEditorVisibilityChanged = onEditorVisibilityChanged
        self.onCaptureOverlayPresented = onCaptureOverlayPresented
        self.onCaptureCompleted = onCaptureCompleted
        self.onCaptureExported = onCaptureExported
        self.onOpenSettingsRequested = onOpenSettingsRequested

        installIPCHandlers()
        installTypographyObserver()
    }

    var isEditorKeyWindow: Bool {
        guard hasActiveEditor else { return false }
        guard let frontmost = NSWorkspace.shared.frontmostApplication else { return false }
        return frontmost.bundleIdentifier == WorkspaceSection.talon.helperBundleIdentifier
    }

    func pushPreferences() {
        let prefs = makePreferencesDTO()
        _ = DockHelperManager.shared.send(.talonPreferences(prefs), to: .talon)
    }

    func startCapture(mode: ScreenshotCaptureMode = .region, waitForMenuDismissal: Bool = false) {
        cancelCapture()
        isCapturing = true

        // Silently pre-warm Talon.app in `.accessory` mode while the display snapshot and
        // in-process overlay selection run so opening the editor after capture has zero cold-launch delay.
        if WorkspaceSection.talon.isHelperAvailable {
            _ = DockHelperManager.shared.activate(.talon, activates: false)
        }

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
        stopActiveVoiceAnnotationIfNeeded()
        rememberCapture(screenshot)

        guard WorkspaceSection.talon.isHelperAvailable else {
            presentCaptureFailure(
                String(
                    localized: "Talon helper app is missing from the Corvanib bundle.",
                    comment: "Error shown when Talon.app cannot be found inside Contents/Helpers."
                )
            )
            return
        }

        let sessionDir: URL
        do {
            sessionDir = try TalonTempImageWriter.makeSessionDirectory(prefix: "editor")
        } catch {
            presentCaptureFailure(error.localizedDescription)
            return
        }

        let imageURL = sessionDir.appendingPathComponent("\(screenshot.captureID.uuidString).rawimg")
        let prefs = makePreferencesDTO()

        Task { @MainActor [weak self] in
            let wrote = await Task.detached(priority: .userInitiated) {
                TalonTempImageWriter.writeRawBitmap(screenshot.image, to: imageURL)
            }.value

            guard let self else {
                try? FileManager.default.removeItem(at: sessionDir)
                return
            }
            guard wrote else {
                try? FileManager.default.removeItem(at: sessionDir)
                self.presentCaptureFailure(
                    String(
                        localized: "Failed to write captured screenshot for Talon.",
                        comment: "Error shown when exporting the captured screenshot to a temp file fails."
                    )
                )
                return
            }

            let dto = TalonCapturedScreenshotDTO(
                captureID: screenshot.captureID,
                imagePath: imageURL.path,
                displayScale: Double(screenshot.displayScale),
                logicalSize: WorkspaceSize(screenshot.logicalSize),
                sourceScreenFrame: WorkspaceRect(screenshot.sourceScreenFrame),
                notice: screenshot.notice,
                capturedAt: screenshot.capturedAt,
                captureMode: screenshot.captureMode.dto,
                sourceAppName: screenshot.sourceAppName,
                sourceBundleID: screenshot.sourceBundleID,
                sourceWindowTitle: screenshot.sourceWindowTitle,
                cleanupFileOnClose: true
            )

            _ = DockHelperManager.shared.ensureLaunched(.talon, andSend: .talonPreferences(prefs))
            _ = DockHelperManager.shared.ensureLaunched(.talon, andSend: .talonOpenEditor(dto))
        }
    }

    func focusEditor(from sourceApp: NSRunningApplication? = nil) {
        guard hasActiveEditor else { return }
        _ = DockHelperManager.shared.send(.talonFocusEditor, to: .talon)
    }

    func closeEditor() {
        stopActiveVoiceAnnotationIfNeeded()
        _ = DockHelperManager.shared.send(.talonCloseEditor, to: .talon)
    }

    /// Forwards the global dictation hotkey to `Talon.app` when Talon is frontmost or actively
    /// recording/transcribing a voice annotation.
    func handleGlobalDictationHotkey(pressed: Bool) -> Bool {
        if activeVoiceRequestID != nil {
            hotkeyConsumedDown = pressed
            _ = DockHelperManager.shared.send(.talonGlobalDictationHotkey(pressed: pressed), to: .talon)
            return true
        }
        if !pressed {
            if hotkeyConsumedDown {
                hotkeyConsumedDown = false
                _ = DockHelperManager.shared.send(.talonGlobalDictationHotkey(pressed: false), to: .talon)
                return true
            }
            return false
        }
        guard isEditorKeyWindow else { return false }
        hotkeyConsumedDown = true
        _ = DockHelperManager.shared.send(.talonGlobalDictationHotkey(pressed: true), to: .talon)
        return true
    }

    // MARK: - IPC Wiring

    private func installIPCHandlers() {
        let manager = DockHelperManager.shared
        manager.setMessageHandler(for: .talon) { [weak self] message in
            self?.handleIncomingMessage(message)
        }

        let previousConnected = manager.onPeerConnected
        manager.onPeerConnected = { [weak self] section, pid in
            previousConnected?(section, pid)
            guard section == .talon else { return }
            self?.pushPreferences()
        }

        let previousDisconnected = manager.onPeerDisconnected
        manager.onPeerDisconnected = { [weak self] section in
            previousDisconnected?(section)
            guard section == .talon else { return }
            self?.handleTalonDisconnected()
        }
    }

    private func handleIncomingMessage(_ message: WorkspaceIPCMessage) {
        switch message {
        case .helperReady(let section) where section == .talon:
            pushPreferences()

        case .talonEditorVisibilityChanged(let visible):
            setEditorVisible(visible)

        case .talonCaptureExported(let captureID, let savedFilePath, let wasCopied, let wasSaved, let annotationText):
            if let captured = capturedByID[captureID] {
                let url = savedFilePath.map { URL(fileURLWithPath: $0) }
                onCaptureExported(captured, url, wasCopied, wasSaved, annotationText)
            }

        case .talonVoiceStart(let requestID):
            startVoiceAnnotation(requestID: requestID)

        case .talonVoiceStop(let requestID):
            if activeVoiceRequestID == requestID {
                stopAudioLevelStream()
                voiceBridge?.stopVoiceAnnotation()
            }

        case .talonVoiceCancel(let requestID):
            if activeVoiceRequestID == requestID {
                activeVoiceRequestID = nil
                stopAudioLevelStream()
                voiceBridge?.cancelVoiceAnnotation()
            }

        case .talonTypographyDefaultsChanged(let fontRaw, let fontSize):
            isApplyingRemoteTypography = true
            defer { isApplyingRemoteTypography = false }
            if let font = AnnotationFont(rawValue: fontRaw) {
                TalonTypographyDefaults.save(font: font)
            }
            TalonTypographyDefaults.save(fontSize: CGFloat(fontSize))

        case .openSettings:
            onOpenSettingsRequested()

        case .helperClosing(let section) where section == .talon:
            stopActiveVoiceAnnotationIfNeeded()
            setEditorVisible(false)

        default:
            break
        }
    }

    private func handleTalonDisconnected() {
        stopActiveVoiceAnnotationIfNeeded()
        if hasActiveEditor {
            setEditorVisible(false)
        }
        hotkeyConsumedDown = false
    }

    private func setEditorVisible(_ visible: Bool) {
        guard hasActiveEditor != visible else { return }
        hasActiveEditor = visible
        onEditorVisibilityChanged(visible)
    }

    // MARK: - Voice Annotation Streaming

    private func startVoiceAnnotation(requestID: UUID) {
        stopAudioLevelStream()
        activeVoiceRequestID = requestID

        guard let voiceBridge else {
            activeVoiceRequestID = nil
            _ = DockHelperManager.shared.send(
                .talonVoiceError(
                    requestID: requestID,
                    message: String(localized: "Voice annotation is unavailable.", comment: "Error when voice bridge is unavailable.")
                ),
                to: .talon
            )
            return
        }

        startAudioLevelStream()
        voiceBridge.startVoiceAnnotation(
            onComplete: { [weak self] transcript in
                guard let self, self.activeVoiceRequestID == requestID else { return }
                self.activeVoiceRequestID = nil
                self.stopAudioLevelStream()
                _ = DockHelperManager.shared.send(.talonVoiceCompleted(requestID: requestID, text: transcript), to: .talon)
            },
            onError: { [weak self] message in
                guard let self, self.activeVoiceRequestID == requestID else { return }
                self.activeVoiceRequestID = nil
                self.stopAudioLevelStream()
                _ = DockHelperManager.shared.send(.talonVoiceError(requestID: requestID, message: message), to: .talon)
            },
            onCancel: { [weak self] in
                guard let self, self.activeVoiceRequestID == requestID else { return }
                self.activeVoiceRequestID = nil
                self.stopAudioLevelStream()
                _ = DockHelperManager.shared.send(.talonVoiceCancelled(requestID: requestID), to: .talon)
            }
        )
    }

    private func stopActiveVoiceAnnotationIfNeeded() {
        guard activeVoiceRequestID != nil else { return }
        activeVoiceRequestID = nil
        stopAudioLevelStream()
        voiceBridge?.cancelVoiceAnnotation()
    }

    private func startAudioLevelStream() {
        audioLevelTask?.cancel()
        audioLevelTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.activeVoiceRequestID != nil else { break }
                let level = self.voiceBridge?.voiceAudioLevel ?? 0
                _ = DockHelperManager.shared.send(.talonVoiceAudioLevel(level), to: .talon)
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    private func stopAudioLevelStream() {
        audioLevelTask?.cancel()
        audioLevelTask = nil
    }

    // MARK: - Preferences & Error Presentation

    private func makePreferencesDTO() -> TalonPreferencesDTO {
        TalonPreferencesDTO(
            saveDirectoryPath: saveDirectoryProvider().path,
            defaultFont: TalonTypographyDefaults.loadFont().rawValue,
            defaultFontSize: Double(TalonTypographyDefaults.loadFontSize()),
            dictationShortcutLabel: voiceBridge?.dictationShortcutLabel ?? "",
            corvidSpecies: corvidSpeciesProvider()
        )
    }

    private func installTypographyObserver() {
        typographyObserverCancellable = NotificationCenter.default
            .publisher(for: TalonTypographyDefaults.didChangeNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isApplyingRemoteTypography else { return }
                    self.pushPreferences()
                }
            }
    }

    private func rememberCapture(_ screenshot: CapturedScreenshot) {
        capturedByID[screenshot.captureID] = screenshot
        capturedOrder.removeAll { $0 == screenshot.captureID }
        capturedOrder.append(screenshot.captureID)
        while capturedOrder.count > 12 {
            let evicted = capturedOrder.removeFirst()
            capturedByID.removeValue(forKey: evicted)
        }
    }

    private func presentCaptureFailure(_ message: String) {
        if DockHelperManager.shared.ensureLaunched(.talon, andSend: .talonCaptureFailure(message: message)) {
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
