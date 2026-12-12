import AppKit
import CoreGraphics
import ScreenCaptureKit
import SwiftUI

// MARK: - Public Capture API

struct CapturedScreenshot: Sendable {
    let image: CGImage
    let displayScale: CGFloat
    let logicalSize: CGSize // pixelSize / displayScale
    let sourceScreenFrame: CGRect
}

enum ScreenshotCaptureMode: String, CaseIterable, Sendable {
    case region
    case window
    case fullScreen
}

enum ScreenshotCaptureError: Error, Equatable, LocalizedError, Sendable {
    case permissionDenied
    case cancelled
    case captureFailed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            String(
                localized: "Screen Recording permission is required to take screenshots.",
                comment: "Error message when Screen Recording permission has not been granted."
            )
        case .cancelled:
            String(
                localized: "Screenshot cancelled.",
                comment: "Error message when the user cancels a screenshot capture."
            )
        case .captureFailed(let detail):
            detail
        }
    }
}

// MARK: - Permission Prompt

/// Presents a single non-blocking explanation when Screen Recording permission is missing.
@MainActor
enum ScreenshotPermissionPrompt {
    static let settingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
    )!

    private static var activePanel: NSPanel?

    static func openSystemSettings() {
        NSWorkspace.shared.open(settingsURL)
    }

    static func showDeniedAlert() {
        if let existing = activePanel, existing.isVisible {
            NSApp.activate()
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 196),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true

        let dismiss: () -> Void = { [weak panel] in
            panel?.orderOut(nil)
            panel?.close()
            if activePanel === panel {
                activePanel = nil
            }
        }

        let rootView = ScreenshotPermissionDeniedView(
            onOpenSettings: {
                openSystemSettings()
                dismiss()
            },
            onDismiss: dismiss
        )
        panel.contentView = NSHostingView(rootView: rootView)
        panel.center()
        activePanel = panel

        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
    }
}

private struct ScreenshotPermissionDeniedView: View {
    let onOpenSettings: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.accentColor.opacity(0.14))
                    Image(systemName: "rectangle.dashed.badge.record")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
                .frame(width: 40, height: 40)

                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        String(
                            localized: "Screen Recording Access Needed",
                            comment: "Title of the alert explaining why Screen Recording permission is required."
                        )
                    )
                    .font(.system(size: 14, weight: .semibold))

                    Text(
                        String(
                            localized: "Screenshots stay private on your Mac.",
                            comment: "Subtitle reassuring the user that captured screenshots remain local."
                        )
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                }
            }

            Text(
                String(
                    localized: "Allow Corvanib in System Settings › Privacy & Security › Screen & System Audio Recording to capture regions, windows, or displays.",
                    comment: "Body text explaining how to grant Screen Recording permission in System Settings."
                )
            )
            .font(.system(size: 12.5))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Spacer()
                Button(
                    String(localized: "Not Now", comment: "Dismiss button in the Screen Recording permission alert.")
                ) {
                    onDismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(
                    String(localized: "Open System Settings", comment: "Button that opens Screen Recording privacy settings.")
                ) {
                    onOpenSettings()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

// MARK: - Geometry & Coordinate Conversion

/// Converts between AppKit global coordinates (primary display bottom-left origin, +Y up)
/// and CoreGraphics / ScreenCaptureKit global coordinates (primary display top-left origin, +Y down).
enum ScreenshotGeometry {
    @MainActor
    static func primaryScreenHeight() -> CGFloat {
        if let primary = screen(for: CGMainDisplayID()) {
            return primary.frame.height
        }
        let cgHeight = CGDisplayBounds(CGMainDisplayID()).height
        if cgHeight > 0 { return cgHeight }
        return NSScreen.screens.first?.frame.height ?? 0
    }

    @MainActor
    static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        return CGDirectDisplayID(number.uint32Value)
    }

    @MainActor
    static func screen(for displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { self.displayID(for: $0) == displayID }
    }

    @MainActor
    static func screen(containing point: NSPoint) -> NSScreen? {
        NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) }
            ?? NSScreen.screens.first { $0.frame.contains(point) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    @MainActor
    static func screen(mostIntersecting appKitRect: CGRect) -> NSScreen? {
        var bestScreen: NSScreen?
        var bestArea: CGFloat = 0
        for candidate in NSScreen.screens {
            let overlap = candidate.frame.intersection(appKitRect)
            guard !overlap.isNull, !overlap.isEmpty else { continue }
            let area = overlap.width * overlap.height
            if area > bestArea {
                bestArea = area
                bestScreen = candidate
            }
        }
        if let bestScreen { return bestScreen }
        let center = NSPoint(x: appKitRect.midX, y: appKitRect.midY)
        return screen(containing: center)
    }

    static func appKitRect(fromCGRect cgRect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(
            x: cgRect.origin.x,
            y: primaryHeight - cgRect.maxY,
            width: cgRect.width,
            height: cgRect.height
        )
    }

    static func cgRect(fromAppKitRect nsRect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(
            x: nsRect.origin.x,
            y: primaryHeight - nsRect.maxY,
            width: nsRect.width,
            height: nsRect.height
        )
    }

    /// Converts an AppKit global selection rect into display-local top-left coordinates for `SCStreamConfiguration.sourceRect`.
    static func displayLocalSourceRect(
        appKitRect: CGRect,
        displayFrame: CGRect,
        primaryHeight: CGFloat
    ) -> CGRect? {
        let cgGlobal = cgRect(fromAppKitRect: appKitRect, primaryHeight: primaryHeight)
        let clamped = cgGlobal.intersection(displayFrame)
        guard !clamped.isNull, clamped.width >= 1, clamped.height >= 1 else { return nil }
        return CGRect(
            x: clamped.origin.x - displayFrame.origin.x,
            y: clamped.origin.y - displayFrame.origin.y,
            width: clamped.width,
            height: clamped.height
        )
    }
}

// MARK: - Window Candidates

struct CaptureWindowCandidate {
    let scWindow: SCWindow
    /// Window bounds in AppKit global screen coordinates.
    let appKitFrame: CGRect
    let title: String
    let appName: String
    let windowID: CGWindowID

    var displayLabel: String {
        if !appName.isEmpty, !title.isEmpty, title != appName {
            return "\(appName) — \(title)"
        }
        return appName.isEmpty ? title : appName
    }
}

// MARK: - Capture Coordinator

@MainActor
final class ScreenshotCaptureCoordinator {
    private static var hasRequestedPermissionThisSession = false
    private static let excludedBundleIDs: Set<String> = [
        "com.apple.dock",
        "com.apple.WindowManager",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.Spotlight",
    ]

    private var activeSession: CaptureOverlaySession?
    private var activeContinuation: CheckedContinuation<CaptureOverlayOutcome, Never>?
    private var previousActiveApp: NSRunningApplication?

    static func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// Checks/requests permission; if denied, returns `.permissionDenied` without looping.
    func capture(initialMode: ScreenshotCaptureMode = .region) async -> Result<CapturedScreenshot, ScreenshotCaptureError> {
        cancel()

        guard Self.hasScreenRecordingPermission() else {
            if !Self.hasRequestedPermissionThisSession {
                Self.hasRequestedPermissionThisSession = true
                _ = CGRequestScreenCaptureAccess()
            }
            return .failure(.permissionDenied)
        }

        let shareableContent: SCShareableContent
        do {
            shareableContent = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        } catch {
            if Self.isPermissionError(error) {
                return .failure(.permissionDenied)
            }
            return .failure(.captureFailed(error.localizedDescription))
        }

        if initialMode == .fullScreen {
            guard let targetScreen = ScreenshotGeometry.screen(containing: NSEvent.mouseLocation) else {
                return .failure(.captureFailed("No active display found."))
            }
            return await captureFullScreen(on: targetScreen, content: shareableContent)
        }

        let candidates = buildWindowCandidates(from: shareableContent, excludingWindowIDs: [])
        let outcome = await runOverlaySelection(initialMode: initialMode, candidates: candidates)

        switch outcome {
        case .cancelled:
            restorePreviousApplication()
            return .failure(.cancelled)

        case .region(let appKitRect, let screen):
            // Let WindowServer composite one clean frame after overlays are ordered out.
            await waitForOverlayDismissal()
            return await captureRegion(appKitRect, on: screen, content: shareableContent)

        case .window(let candidate):
            await waitForOverlayDismissal()
            return await captureWindow(candidate)

        case .fullScreen(let screen):
            await waitForOverlayDismissal()
            return await captureFullScreen(on: screen, content: shareableContent)
        }
    }

    func cancel() {
        let session = activeSession
        activeSession = nil
        session?.teardown()
        resumeOverlay(with: .cancelled)
    }

    // MARK: - Overlay Lifecycle

    private func runOverlaySelection(
        initialMode: ScreenshotCaptureMode,
        candidates: [CaptureWindowCandidate]
    ) async -> CaptureOverlayOutcome {
        let frontmost = NSWorkspace.shared.frontmostApplication
        if let frontmost,
           frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier,
           !DockHelperManager.shared.isHelperApplication(frontmost) {
            previousActiveApp = frontmost
        } else {
            previousActiveApp = nil
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.activeContinuation = continuation
                let session = CaptureOverlaySession(
                    initialMode: initialMode,
                    windowCandidates: candidates
                ) { [weak self] outcome in
                    guard let self else { return }
                    self.activeSession = nil
                    self.resumeOverlay(with: outcome)
                }
                self.activeSession = session
                session.present()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel()
            }
        }
    }

    private func resumeOverlay(with outcome: CaptureOverlayOutcome) {
        guard let continuation = activeContinuation else { return }
        activeContinuation = nil
        continuation.resume(returning: outcome)
    }

    private func restorePreviousApplication() {
        guard let previous = previousActiveApp else { return }
        previousActiveApp = nil
        if !previous.isTerminated {
            NSApp.yieldActivation(to: previous)
            previous.activate()
        }
    }

    private func waitForOverlayDismissal() async {
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(40))
    }

    // MARK: - Window Candidate Filtering

    private func buildWindowCandidates(
        from content: SCShareableContent,
        excludingWindowIDs: Set<CGWindowID>
    ) -> [CaptureWindowCandidate] {
        let primaryHeight = ScreenshotGeometry.primaryScreenHeight()
        let zOrderRank = Self.onScreenWindowZOrder()
        let ownPID = ProcessInfo.processInfo.processIdentifier

        var ranked: [(rank: Int, fallbackIndex: Int, candidate: CaptureWindowCandidate)] = []
        ranked.reserveCapacity(content.windows.count)

        for (index, window) in content.windows.enumerated() {
            guard window.isOnScreen else { continue }
            guard window.windowLayer == 0 else { continue }
            guard !excludingWindowIDs.contains(window.windowID) else { continue }
            guard window.frame.width >= 24, window.frame.height >= 24 else { continue }

            if let bundleID = window.owningApplication?.bundleIdentifier,
               Self.excludedBundleIDs.contains(bundleID) {
                continue
            }

            // Exclude our own auxiliary/status windows if any slipped onto layer 0.
            if window.owningApplication?.processID == ownPID {
                let isOverlay = NSApp.windows.contains {
                    UInt32(exactly: $0.windowNumber) == window.windowID && ($0 is NSPanel || $0.level != .normal)
                }
                if isOverlay { continue }
            }

            let appKitFrame = ScreenshotGeometry.appKitRect(fromCGRect: window.frame, primaryHeight: primaryHeight)
            let appName = window.owningApplication?.applicationName ?? ""
            let title = window.title ?? ""
            let candidate = CaptureWindowCandidate(
                scWindow: window,
                appKitFrame: appKitFrame,
                title: title,
                appName: appName,
                windowID: window.windowID
            )
            let rank = zOrderRank[window.windowID] ?? (Int.max - content.windows.count + index)
            ranked.append((rank, index, candidate))
        }

        ranked.sort { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            return lhs.fallbackIndex < rhs.fallbackIndex
        }
        return ranked.map(\.candidate)
    }

    /// Queries CoreGraphics for front-to-back on-screen window order so hover hit-testing matches visual stacking.
    private static func onScreenWindowZOrder() -> [CGWindowID: Int] {
        guard let infoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return [:]
        }
        var order: [CGWindowID: Int] = [:]
        order.reserveCapacity(infoList.count)
        for (index, info) in infoList.enumerated() {
            if let number = info[kCGWindowNumber as String] as? UInt32 {
                order[CGWindowID(number)] = index
            }
        }
        return order
    }

    // MARK: - ScreenCaptureKit Execution

    private func captureRegion(
        _ appKitRect: CGRect,
        on preferredScreen: NSScreen,
        content: SCShareableContent
    ) async -> Result<CapturedScreenshot, ScreenshotCaptureError> {
        let targetScreen = ScreenshotGeometry.screen(mostIntersecting: appKitRect) ?? preferredScreen
        guard let display = matchingDisplay(for: targetScreen, in: content) else {
            return .failure(.captureFailed("Could not locate display for the selected region."))
        }

        let primaryHeight = ScreenshotGeometry.primaryScreenHeight()
        guard let sourceRect = ScreenshotGeometry.displayLocalSourceRect(
            appKitRect: appKitRect,
            displayFrame: display.frame,
            primaryHeight: primaryHeight
        ) else {
            return .failure(.captureFailed("Selected region is empty."))
        }

        let scale = max(1, targetScreen.backingScaleFactor)
        let config = SCStreamConfiguration()
        config.sourceRect = sourceRect
        config.width = max(1, Int(round(sourceRect.width * scale)))
        config.height = max(1, Int(round(sourceRect.height * scale)))
        config.scalesToFit = true
        config.showsCursor = false

        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        return await performImageCapture(filter: filter, configuration: config, scale: scale, screenFrame: targetScreen.frame)
    }

    private func captureWindow(_ candidate: CaptureWindowCandidate) async -> Result<CapturedScreenshot, ScreenshotCaptureError> {
        let scWindow = candidate.scWindow
        let screen = ScreenshotGeometry.screen(mostIntersecting: candidate.appKitFrame)
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let scale = max(1, screen?.backingScaleFactor ?? 2.0)

        let config = SCStreamConfiguration()
        config.width = max(1, Int(round(scWindow.frame.width * scale)))
        config.height = max(1, Int(round(scWindow.frame.height * scale)))
        config.scalesToFit = true
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true

        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        return await performImageCapture(
            filter: filter,
            configuration: config,
            scale: scale,
            screenFrame: screen?.frame ?? candidate.appKitFrame
        )
    }

    private func captureFullScreen(
        on screen: NSScreen,
        content: SCShareableContent
    ) async -> Result<CapturedScreenshot, ScreenshotCaptureError> {
        guard let display = matchingDisplay(for: screen, in: content) else {
            return .failure(.captureFailed("Could not locate display to capture."))
        }

        let scale = max(1, screen.backingScaleFactor)
        let config = SCStreamConfiguration()
        config.sourceRect = CGRect(origin: .zero, size: display.frame.size)
        config.width = max(1, Int(round(display.frame.width * scale)))
        config.height = max(1, Int(round(display.frame.height * scale)))
        config.scalesToFit = true
        config.showsCursor = false

        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        return await performImageCapture(filter: filter, configuration: config, scale: scale, screenFrame: screen.frame)
    }

    private func performImageCapture(
        filter: SCContentFilter,
        configuration: SCStreamConfiguration,
        scale: CGFloat,
        screenFrame: CGRect
    ) async -> Result<CapturedScreenshot, ScreenshotCaptureError> {
        do {
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: configuration
            )
            let logicalSize = CGSize(
                width: CGFloat(image.width) / scale,
                height: CGFloat(image.height) / scale
            )
            return .success(
                CapturedScreenshot(
                    image: image,
                    displayScale: scale,
                    logicalSize: logicalSize,
                    sourceScreenFrame: screenFrame
                )
            )
        } catch {
            if Self.isPermissionError(error) {
                return .failure(.permissionDenied)
            }
            return .failure(.captureFailed(error.localizedDescription))
        }
    }

    private func matchingDisplay(for screen: NSScreen, in content: SCShareableContent) -> SCDisplay? {
        if let displayID = ScreenshotGeometry.displayID(for: screen),
           let exact = content.displays.first(where: { $0.displayID == displayID }) {
            return exact
        }
        let primaryHeight = ScreenshotGeometry.primaryScreenHeight()
        let cgScreenFrame = ScreenshotGeometry.cgRect(fromAppKitRect: screen.frame, primaryHeight: primaryHeight)
        return content.displays.first { $0.frame.equalTo(cgScreenFrame) } ?? content.displays.first
    }

    private static func isPermissionError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == SCStreamErrorDomain && nsError.code == SCStreamError.userDeclined.rawValue
    }
}
