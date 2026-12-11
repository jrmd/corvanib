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
            }
        )
    }

    func configureScreenshots() {
        let session = screenshotSession
        onScreenshotCaptureRequested = { [weak session] mode in
            session?.startCapture(mode: mode)
        }
        onGlobalDictationForScreenshotEditor = { [weak session] pressed in
            session?.handleGlobalDictationHotkey(pressed: pressed) ?? false
        }
    }
}
