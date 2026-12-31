import AppKit
import CorvanibCore
import Foundation

extension AppController {
    func makeScreenshotSession() -> ScreenshotSessionController {
        ScreenshotSessionController(
            voiceBridge: self,
            saveDirectoryProvider: { [weak self] in
                self?.screenshotSaveDirectory ?? AppStorage.shared.defaultScreenshotsDirectory()
            },
            corvidSpeciesProvider: { [weak self] in
                self?.corvidSpecies.rawValue ?? "crow"
            },
            onEditorVisibilityChanged: { _ in
                // Talon.app runs as an independent `.regular` helper process and manages its own
                // Dock icon, window focus, and ⌘-Tab presence natively.
            },
            onCaptureOverlayPresented: { [weak self] in
                self?.dismissMenuBarWindowIfOpen()
            },
            onCaptureCompleted: { [weak self] captured in
                self?.indexTalonCapture(captured)
            },
            onCaptureExported: { [weak self] captured, savedFileURL, wasCopied, wasSaved, annotationText in
                self?.updateTalonCaptureExport(
                    captured,
                    savedFileURL: savedFileURL,
                    wasCopied: wasCopied,
                    wasSaved: wasSaved,
                    annotationText: annotationText
                )
            },
            onOpenSettingsRequested: { [weak self] in
                self?.openSettingsWindow()
            }
        )
    }

    func configureScreenshots() {
        let session = screenshotSession
        onScreenshotCaptureRequested = { [weak session] mode, waitForMenuDismissal in
            session?.startCapture(mode: mode, waitForMenuDismissal: waitForMenuDismissal)
        }
        onGlobalDictationForScreenshotEditor = { [weak session] pressed in
            session?.handleGlobalDictationHotkey(pressed: pressed) ?? false
        }
    }
}
