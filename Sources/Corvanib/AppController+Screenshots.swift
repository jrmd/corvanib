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
            onEditorVisibilityChanged: { visible in
                if visible {
                    DockPresence.retain(.screenshotEditor)
                } else {
                    DockPresence.release(.screenshotEditor)
                }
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
