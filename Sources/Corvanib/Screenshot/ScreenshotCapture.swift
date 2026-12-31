import AppKit
import CoreGraphics
import CoreVideo
import CorvanibCore
import ScreenCaptureKit
import SwiftUI

// MARK: - Public Capture API

struct CapturedScreenshot: Sendable {
    let image: CGImage
    let displayScale: CGFloat
    let logicalSize: CGSize // pixelSize / displayScale
    let sourceScreenFrame: CGRect
    let notice: String?
    let captureID: UUID
    let capturedAt: Date
    let captureMode: ScreenshotCaptureMode
    let sourceAppName: String?
    let sourceBundleID: String?
    let sourceWindowTitle: String?

    init(
        image: CGImage,
        displayScale: CGFloat,
        logicalSize: CGSize,
        sourceScreenFrame: CGRect,
        notice: String? = nil,
        captureID: UUID = UUID(),
        capturedAt: Date = Date(),
        captureMode: ScreenshotCaptureMode = .region,
        sourceAppName: String? = nil,
        sourceBundleID: String? = nil,
        sourceWindowTitle: String? = nil
    ) {
        self.image = image
        self.displayScale = displayScale
        self.logicalSize = logicalSize
        self.sourceScreenFrame = sourceScreenFrame
        self.notice = notice
        self.captureID = captureID
        self.capturedAt = capturedAt
        self.captureMode = captureMode
        self.sourceAppName = sourceAppName
        self.sourceBundleID = sourceBundleID
        self.sourceWindowTitle = sourceWindowTitle
    }
}

struct FrozenDisplaySnapshot: Sendable {
    let displayID: CGDirectDisplayID
    let image: CGImage
    let displayScale: CGFloat
    /// Display bounds in CoreGraphics global coordinates (top-left origin, matching `SCDisplay.frame`).
    let displayFrame: CGRect
    /// Display bounds in AppKit global coordinates (bottom-left origin, matching `NSScreen.frame`).
    let screenFrame: CGRect
}

enum ScreenshotCaptureMode: String, CaseIterable, Sendable {
    case region
    case window
    case scrolling
    case fullScreen

    var dto: TalonCaptureModeDTO {
        switch self {
        case .region: .region
        case .window: .window
        case .scrolling: .scrolling
        case .fullScreen: .fullScreen
        }
    }
}

// MARK: - Fast Lossless Temp Image Writer

enum TalonTempImageWriter {
    /// Writes a `CGImage` losslessly in native pixel format (zero BGRA<->RGBA swizzle, full
    /// Retina resolution and embedded ICC color space preserved) with `0600` POSIX permissions
    /// inside a `0700` session directory.
    static func writeRawBitmap(_ image: CGImage, to fileURL: URL) -> Bool {
        RawBitmapTransfer.write(image, to: fileURL)
    }

    @MainActor
    static func makeSessionDirectory(prefix: String) throws -> URL {
        let base = DockHelperManager.shared.tempMediaDirectory
        try WorkspaceIPCSocketPath.ensurePrivateDirectory(at: base)
        let sessionDir = base.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try WorkspaceIPCSocketPath.ensurePrivateDirectory(at: sessionDir)
        return sessionDir
    }
}

enum ScreenshotCaptureError: Error, Equatable, LocalizedError, Sendable {
    case permissionDenied
    case accessibilityDenied
    case cancelled
    case captureFailed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            String(
                localized: "Screen Recording permission is required to take screenshots.",
                comment: "Error message when Screen Recording permission has not been granted."
            )
        case .accessibilityDenied:
            String(
                localized: "Accessibility permission is required for auto-scrolling screenshots.",
                comment: "Error message when Accessibility permission has not been granted for auto-scrolling."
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
    static let accessibilitySettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    )!

    private static var activePanel: NSPanel?
    private static var activeCloseObserver: NSObjectProtocol?

    static func openSystemSettings() {
        NSWorkspace.shared.open(settingsURL)
    }

    static func openAccessibilitySettings() {
        NSWorkspace.shared.open(accessibilitySettingsURL)
    }

    static func showAccessibilityDeniedAlert() {
        showPermissionAlert(
            title: String(
                localized: "Accessibility Access Needed",
                comment: "Title of the alert explaining why Accessibility permission is required for auto-scrolling."
            ),
            subtitle: String(
                localized: "Auto-scrolling sends scroll gestures locally on your Mac.",
                comment: "Subtitle explaining how Accessibility is used for auto-scrolling screenshots."
            ),
            body: String(
                localized: "Allow Corvanib in System Settings › Privacy & Security › Accessibility so Talon can auto-scroll web pages and windows.",
                comment: "Body text explaining how to grant Accessibility permission in System Settings."
            ),
            systemImage: "scroll",
            onOpenSettings: { openAccessibilitySettings() }
        )
    }

    static func showDeniedAlert() {
        showPermissionAlert(
            title: String(
                localized: "Screen Recording Access Needed",
                comment: "Title of the alert explaining why Screen Recording permission is required."
            ),
            subtitle: String(
                localized: "Screenshots stay private on your Mac.",
                comment: "Subtitle reassuring the user that captured screenshots remain local."
            ),
            body: String(
                localized: "Allow Corvanib in System Settings › Privacy & Security › Screen & System Audio Recording to capture regions, windows, or displays.",
                comment: "Body text explaining how to grant Screen Recording permission in System Settings."
            ),
            systemImage: "rectangle.dashed.badge.record",
            onOpenSettings: { openSystemSettings() }
        )
    }

    private static func showPermissionAlert(
        title: String,
        subtitle: String,
        body: String,
        systemImage: String,
        onOpenSettings: @escaping () -> Void
    ) {
        if let existing = activePanel, existing.isVisible {
            NSApp.activate(ignoringOtherApps: true)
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
        panel.titlebarAppearsTransparent = false
        panel.titlebarSeparatorStyle = .none
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true

        if let oldObserver = activeCloseObserver {
            NotificationCenter.default.removeObserver(oldObserver)
            activeCloseObserver = nil
        }

        let dismiss: () -> Void = { [weak panel] in
            panel?.orderOut(nil)
            panel?.contentView = nil
            panel?.close()
            if activePanel === panel {
                activePanel = nil
            }
            if let observer = activeCloseObserver {
                NotificationCenter.default.removeObserver(observer)
                activeCloseObserver = nil
            }
        }

        activeCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: panel,
            queue: .main
        ) { [weak panel] _ in
            MainActor.assumeIsolated {
                panel?.contentView = nil
                if activePanel === panel {
                    activePanel = nil
                }
                if let observer = activeCloseObserver {
                    NotificationCenter.default.removeObserver(observer)
                    activeCloseObserver = nil
                }
            }
        }

        let rootView = ScreenshotPermissionDeniedView(
            title: title,
            subtitle: subtitle,
            bodyText: body,
            systemImage: systemImage,
            onOpenSettings: {
                onOpenSettings()
                dismiss()
            },
            onDismiss: dismiss
        )
        panel.contentView = NSHostingView(rootView: rootView)
        panel.center()
        activePanel = panel

        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }
}

private struct ScreenshotPermissionDeniedView: View {
    let title: String
    let subtitle: String
    let bodyText: String
    let systemImage: String
    let onOpenSettings: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.accentColor.opacity(0.14))
                    Image(systemName: systemImage)
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
                .frame(width: 40, height: 40)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))

                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }

            Text(bodyText)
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
    private static var hasRequestedAccessibilityThisSession = false
    private static let excludedBundleIDs: Set<String> = [
        "com.apple.dock",
        "com.apple.WindowManager",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.Spotlight",
    ]

    private var activeSession: CaptureOverlaySession?
    private var activeScrollingSession: ScrollingCaptureSession?
    private var activeContinuation: CheckedContinuation<CaptureOverlayOutcome, Never>?
    private var previousActiveApp: NSRunningApplication?
    private var previousAppForFocusRestore: NSRunningApplication?

    static func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    static func ensureAccessibilityPermission() -> Bool {
        if AXIsProcessTrusted() {
            return true
        }
        if !hasRequestedAccessibilityThisSession {
            hasRequestedAccessibilityThisSession = true
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }
        return false
    }

    /// Checks/requests permission; if denied, returns `.permissionDenied` without looping.
    func capture(
        initialMode: ScreenshotCaptureMode = .region,
        waitForMenuDismissal: Bool = false,
        onOverlayPresented: (@MainActor () -> Void)? = nil
    ) async -> Result<CapturedScreenshot, ScreenshotCaptureError> {
        cancel()

        guard Self.hasScreenRecordingPermission() else {
            if !Self.hasRequestedPermissionThisSession {
                Self.hasRequestedPermissionThisSession = true
                _ = CGRequestScreenCaptureAccess()
            }
            return .failure(.permissionDenied)
        }

        if initialMode == .scrolling && !Self.ensureAccessibilityPermission() {
            return .failure(.accessibilityDenied)
        }

        if waitForMenuDismissal {
            await waitForMenuBarDismissal()
            guard !Task.isCancelled else { return .failure(.cancelled) }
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

        guard !Task.isCancelled else { return .failure(.cancelled) }

        if initialMode == .fullScreen {
            guard let targetScreen = ScreenshotGeometry.screen(containing: NSEvent.mouseLocation) else {
                return .failure(.captureFailed("No active display found."))
            }
            recordPreviousActiveApp()
            return await captureFullScreen(on: targetScreen, content: shareableContent)
        }

        // Snapshot every display BEFORE presenting or activating the overlay so open menus,
        // popovers (including Corvanib's own MenuBarExtra), dropdowns, and hover states stay frozen.
        var frozenDisplays: [CGDirectDisplayID: FrozenDisplaySnapshot]
        switch await captureFrozenDisplays(content: shareableContent) {
        case .success(let snapshots):
            frozenDisplays = snapshots
        case .failure(let error):
            return .failure(error)
        }

        guard !Task.isCancelled else { return .failure(.cancelled) }

        let candidates = buildWindowCandidates(from: shareableContent, excludingWindowIDs: [])
        let outcome = await runOverlaySelection(
            initialMode: initialMode,
            candidates: candidates,
            frozenDisplays: frozenDisplays,
            onOverlayPresented: onOverlayPresented
        )

        switch outcome {
        case .cancelled:
            frozenDisplays.removeAll()
            restorePreviousApplication()
            return .failure(.cancelled)

        case .region(let appKitRect, let screen):
            if let cropped = cropFrozenRegion(appKitRect, on: screen, from: frozenDisplays) {
                frozenDisplays.removeAll()
                previousAppForFocusRestore = nil
                return .success(cropped)
            }
            frozenDisplays.removeAll()
            previousAppForFocusRestore = nil
            // Fallback if the target display had no frozen snapshot.
            await waitForOverlayDismissal()
            return await captureRegion(appKitRect, on: screen, content: shareableContent)

        case .window(let candidate):
            frozenDisplays.removeAll()
            restorePreviousApplication()
            await waitForOverlayDismissal()
            return await captureWindow(candidate)

        case .scrolling(let appKitRect, let screen):
            frozenDisplays.removeAll()
            guard Self.ensureAccessibilityPermission() else {
                restorePreviousApplication()
                return .failure(.accessibilityDenied)
            }
            guard let display = matchingDisplay(for: screen, in: shareableContent) else {
                restorePreviousApplication()
                return .failure(.captureFailed("Could not locate display for scrolling capture."))
            }
            let prevApp = previousActiveApp
            previousActiveApp = nil
            previousAppForFocusRestore = nil
            let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
            let filterScale = CGFloat(filter.pointPixelScale)
            let fallbackScale = max(1, filterScale > 0 ? filterScale : screen.backingScaleFactor)
            let displayID = ScreenshotGeometry.displayID(for: screen) ?? display.displayID
            let native = Self.nativeBackingPixelSize(
                displayID: displayID,
                logicalSize: display.frame.size,
                fallbackScale: fallbackScale
            )
            await waitForOverlayDismissal()
            let scrolling = ScrollingCaptureSession(
                appKitRect: appKitRect,
                screen: screen,
                display: display,
                scale: native.scale,
                previousActiveApp: prevApp
            )
            activeScrollingSession = scrolling
            let result = await scrolling.run()
            if activeScrollingSession === scrolling {
                activeScrollingSession = nil
            }
            return result

        case .fullScreen(let screen):
            if let snapshot = frozenSnapshot(for: screen, in: frozenDisplays) {
                frozenDisplays.removeAll()
                previousAppForFocusRestore = nil
                return .success(makeCapturedScreenshot(from: snapshot))
            }
            frozenDisplays.removeAll()
            previousAppForFocusRestore = nil
            await waitForOverlayDismissal()
            return await captureFullScreen(on: screen, content: shareableContent)
        }
    }

    func cancel() {
        let session = activeSession
        activeSession = nil
        session?.teardown()
        activeScrollingSession?.cancel()
        activeScrollingSession = nil
        resumeOverlay(with: .cancelled)
    }

    // MARK: - Overlay Lifecycle

    private func recordPreviousActiveApp() {
        let frontmost = NSWorkspace.shared.frontmostApplication
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if let frontmost, frontmost.processIdentifier != ownPID {
            previousAppForFocusRestore = frontmost
            if !DockHelperManager.shared.isHelperApplication(frontmost) {
                previousActiveApp = frontmost
            } else {
                previousActiveApp = nil
            }
        } else {
            previousActiveApp = nil
            previousAppForFocusRestore = nil
        }
    }

    private static func normalizedMetadataString(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Best-effort lookup of the frontmost layer-0 on-screen window title owned by `pid`.
    static func frontmostWindowTitle(for pid: pid_t) -> String? {
        guard let infoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return nil
        }
        for info in infoList {
            guard let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue, layer == 0,
                  let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, ownerPID == pid else {
                continue
            }
            if let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
               let rect = CGRect(dictionaryRepresentation: boundsDict),
               (rect.width < 24 || rect.height < 24) {
                continue
            }
            guard let title = info[kCGWindowName as String] as? String else {
                return nil
            }
            return normalizedMetadataString(title)
        }
        return nil
    }

    private func previousAppMetadata() -> (appName: String?, bundleID: String?, windowTitle: String?) {
        guard let app = previousActiveApp else { return (nil, nil, nil) }
        return (
            appName: Self.normalizedMetadataString(app.localizedName),
            bundleID: Self.normalizedMetadataString(app.bundleIdentifier),
            windowTitle: Self.frontmostWindowTitle(for: app.processIdentifier)
        )
    }

    private func runOverlaySelection(
        initialMode: ScreenshotCaptureMode,
        candidates: [CaptureWindowCandidate],
        frozenDisplays: [CGDirectDisplayID: FrozenDisplaySnapshot],
        onOverlayPresented: (@MainActor () -> Void)?
    ) async -> CaptureOverlayOutcome {
        recordPreviousActiveApp()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.activeContinuation = continuation
                let session = CaptureOverlaySession(
                    initialMode: initialMode,
                    windowCandidates: candidates,
                    frozenDisplays: frozenDisplays,
                    onOverlayPresented: onOverlayPresented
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
        let target = previousAppForFocusRestore ?? previousActiveApp
        previousActiveApp = nil
        previousAppForFocusRestore = nil
        if let target, !target.isTerminated {
            NSApp.yieldActivation(to: target)
            target.activate()
        }
    }

    private func waitForOverlayDismissal() async {
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(40))
    }

    private func waitForMenuBarDismissal() async {
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(60))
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

    // MARK: - Frozen Display Snapshots

    private func captureFrozenDisplays(
        content: SCShareableContent
    ) async -> Result<[CGDirectDisplayID: FrozenDisplaySnapshot], ScreenshotCaptureError> {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return .success([:]) }

        struct CaptureJob {
            let displayID: CGDirectDisplayID
            let filter: SCContentFilter
            let config: SCStreamConfiguration
            let scale: CGFloat
            let displayFrame: CGRect
            let screenFrame: CGRect
        }

        var jobs: [CaptureJob] = []
        jobs.reserveCapacity(screens.count)

        for screen in screens {
            guard let display = matchingDisplay(for: screen, in: content) else { continue }
            let displayID = ScreenshotGeometry.displayID(for: screen) ?? display.displayID
            let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
            let filterScale = CGFloat(filter.pointPixelScale)
            let fallbackScale = max(1, filterScale > 0 ? filterScale : screen.backingScaleFactor)
            let native = Self.nativeBackingPixelSize(
                displayID: displayID,
                logicalSize: display.frame.size,
                fallbackScale: fallbackScale
            )
            let config = Self.makeCaptureConfiguration(
                width: native.width,
                height: native.height,
                sourceRect: CGRect(origin: .zero, size: display.frame.size)
            )
            jobs.append(
                CaptureJob(
                    displayID: displayID,
                    filter: filter,
                    config: config,
                    scale: native.scale,
                    displayFrame: display.frame,
                    screenFrame: screen.frame
                )
            )
        }

        guard !jobs.isEmpty else { return .success([:]) }

        var snapshots: [CGDirectDisplayID: FrozenDisplaySnapshot] = [:]
        var permissionDenied = false

        await withTaskGroup(of: (CGDirectDisplayID, Result<FrozenDisplaySnapshot, Error>).self) { group in
            for job in jobs {
                group.addTask {
                    do {
                        let image = try await SCScreenshotManager.captureImage(
                            contentFilter: job.filter,
                            configuration: job.config
                        )
                        let snapshot = FrozenDisplaySnapshot(
                            displayID: job.displayID,
                            image: image,
                            displayScale: job.scale,
                            displayFrame: job.displayFrame,
                            screenFrame: job.screenFrame
                        )
                        return (job.displayID, .success(snapshot))
                    } catch {
                        return (job.displayID, .failure(error))
                    }
                }
            }

            for await (displayID, result) in group {
                switch result {
                case .success(let snapshot):
                    snapshots[displayID] = snapshot
                case .failure(let error):
                    if Self.isPermissionError(error) {
                        permissionDenied = true
                    }
                }
            }
        }

        if permissionDenied {
            return .failure(.permissionDenied)
        }
        return .success(snapshots)
    }

    private func frozenSnapshot(
        for screen: NSScreen,
        in frozenDisplays: [CGDirectDisplayID: FrozenDisplaySnapshot]
    ) -> FrozenDisplaySnapshot? {
        if let displayID = ScreenshotGeometry.displayID(for: screen),
           let exact = frozenDisplays[displayID] {
            return exact
        }
        return frozenDisplays.values.first { $0.screenFrame.equalTo(screen.frame) }
    }

    private func cropFrozenRegion(
        _ appKitRect: CGRect,
        on preferredScreen: NSScreen,
        from frozenDisplays: [CGDirectDisplayID: FrozenDisplaySnapshot]
    ) -> CapturedScreenshot? {
        let targetScreen = ScreenshotGeometry.screen(mostIntersecting: appKitRect) ?? preferredScreen
        guard let snapshot = frozenSnapshot(for: targetScreen, in: frozenDisplays) else { return nil }

        let primaryHeight = ScreenshotGeometry.primaryScreenHeight()
        guard let cropped = ScreenshotRenderer.cropDisplaySnapshot(
            snapshot.image,
            appKitSelectionRect: appKitRect,
            displayFrame: snapshot.displayFrame,
            primaryScreenHeight: primaryHeight
        ) else {
            return nil
        }

        let logicalSize = CGSize(
            width: CGFloat(cropped.width) / snapshot.displayScale,
            height: CGFloat(cropped.height) / snapshot.displayScale
        )
        let metadata = previousAppMetadata()
        return CapturedScreenshot(
            image: cropped,
            displayScale: snapshot.displayScale,
            logicalSize: logicalSize,
            sourceScreenFrame: snapshot.screenFrame,
            captureMode: .region,
            sourceAppName: metadata.appName,
            sourceBundleID: metadata.bundleID,
            sourceWindowTitle: metadata.windowTitle
        )
    }

    private func makeCapturedScreenshot(from snapshot: FrozenDisplaySnapshot) -> CapturedScreenshot {
        let logicalSize = CGSize(
            width: CGFloat(snapshot.image.width) / snapshot.displayScale,
            height: CGFloat(snapshot.image.height) / snapshot.displayScale
        )
        let metadata = previousAppMetadata()
        return CapturedScreenshot(
            image: snapshot.image,
            displayScale: snapshot.displayScale,
            logicalSize: logicalSize,
            sourceScreenFrame: snapshot.screenFrame,
            captureMode: .fullScreen,
            sourceAppName: metadata.appName,
            sourceBundleID: metadata.bundleID,
            sourceWindowTitle: metadata.windowTitle
        )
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

        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let filterScale = CGFloat(filter.pointPixelScale)
        let scale = max(1, filterScale > 0 ? filterScale : targetScreen.backingScaleFactor)
        let alignedSource = Self.pixelAlignedRect(
            sourceRect,
            scale: scale,
            bounds: CGRect(origin: .zero, size: display.frame.size)
        )
        let config = Self.makeCaptureConfiguration(
            width: Int(round(alignedSource.width * scale)),
            height: Int(round(alignedSource.height * scale)),
            sourceRect: alignedSource
        )
        let metadata = previousAppMetadata()
        return await performImageCapture(
            filter: filter,
            configuration: config,
            scale: scale,
            screenFrame: targetScreen.frame,
            captureMode: .region,
            sourceAppName: metadata.appName,
            sourceBundleID: metadata.bundleID,
            sourceWindowTitle: metadata.windowTitle
        )
    }

    private func captureWindow(_ candidate: CaptureWindowCandidate) async -> Result<CapturedScreenshot, ScreenshotCaptureError> {
        let scWindow = candidate.scWindow
        let screen = ScreenshotGeometry.screen(mostIntersecting: candidate.appKitFrame)
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        let filterScale = CGFloat(filter.pointPixelScale)
        let scale = max(1, filterScale > 0 ? filterScale : (screen?.backingScaleFactor ?? 2.0))
        let contentSize = (filter.contentRect.width > 0 && filter.contentRect.height > 0)
            ? filter.contentRect.size
            : scWindow.frame.size

        let config = Self.makeCaptureConfiguration(
            width: Int(round(contentSize.width * scale)),
            height: Int(round(contentSize.height * scale))
        )
        config.ignoreShadowsSingleWindow = true

        return await performImageCapture(
            filter: filter,
            configuration: config,
            scale: scale,
            screenFrame: screen?.frame ?? candidate.appKitFrame,
            captureMode: .window,
            sourceAppName: Self.normalizedMetadataString(candidate.appName),
            sourceBundleID: Self.normalizedMetadataString(scWindow.owningApplication?.bundleIdentifier),
            sourceWindowTitle: Self.normalizedMetadataString(candidate.title)
        )
    }

    private func captureFullScreen(
        on screen: NSScreen,
        content: SCShareableContent
    ) async -> Result<CapturedScreenshot, ScreenshotCaptureError> {
        guard let display = matchingDisplay(for: screen, in: content) else {
            return .failure(.captureFailed("Could not locate display to capture."))
        }

        let displayID = ScreenshotGeometry.displayID(for: screen) ?? display.displayID
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let filterScale = CGFloat(filter.pointPixelScale)
        let fallbackScale = max(1, filterScale > 0 ? filterScale : screen.backingScaleFactor)
        let native = Self.nativeBackingPixelSize(
            displayID: displayID,
            logicalSize: display.frame.size,
            fallbackScale: fallbackScale
        )
        let config = Self.makeCaptureConfiguration(
            width: native.width,
            height: native.height,
            sourceRect: CGRect(origin: .zero, size: display.frame.size)
        )
        let metadata = previousAppMetadata()
        return await performImageCapture(
            filter: filter,
            configuration: config,
            scale: native.scale,
            screenFrame: screen.frame,
            captureMode: .fullScreen,
            sourceAppName: metadata.appName,
            sourceBundleID: metadata.bundleID,
            sourceWindowTitle: metadata.windowTitle
        )
    }

    private static func makeCaptureConfiguration(
        width: Int,
        height: Int,
        sourceRect: CGRect? = nil
    ) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        if let sourceRect {
            config.sourceRect = sourceRect
        }
        config.width = max(1, width)
        config.height = max(1, height)
        // SCStreamConfiguration defaults to 420v (YUV 4:2:0) and .automatic resolution;
        // force full-range 4:4:4 BGRA at native backing resolution so UI text stays crisp.
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.captureResolution = .best
        config.scalesToFit = true
        config.showsCursor = false
        return config
    }

    private static func nativeBackingPixelSize(
        displayID: CGDirectDisplayID,
        logicalSize: CGSize,
        fallbackScale: CGFloat
    ) -> (width: Int, height: Int, scale: CGFloat) {
        if let mode = CGDisplayCopyDisplayMode(displayID),
           mode.pixelWidth > 0, mode.pixelHeight > 0,
           logicalSize.width > 0, logicalSize.height > 0 {
            let scaleX = CGFloat(mode.pixelWidth) / logicalSize.width
            let scaleY = CGFloat(mode.pixelHeight) / logicalSize.height
            if abs(scaleX - scaleY) < 0.05, scaleX >= 1 {
                return (mode.pixelWidth, mode.pixelHeight, scaleX)
            }
        }
        let scale = max(1, fallbackScale)
        return (
            max(1, Int(round(logicalSize.width * scale))),
            max(1, Int(round(logicalSize.height * scale))),
            scale
        )
    }

    private static func pixelAlignedRect(_ rect: CGRect, scale: CGFloat, bounds: CGRect) -> CGRect {
        let s = max(1, scale)
        let minX = (rect.minX * s).rounded(.down) / s
        let minY = (rect.minY * s).rounded(.down) / s
        let maxX = (rect.maxX * s).rounded(.up) / s
        let maxY = (rect.maxY * s).rounded(.up) / s
        let aligned = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            .intersection(bounds)
        guard !aligned.isNull, aligned.width >= 1 / s, aligned.height >= 1 / s else { return rect }
        return aligned
    }

    private func performImageCapture(
        filter: SCContentFilter,
        configuration: SCStreamConfiguration,
        scale: CGFloat,
        screenFrame: CGRect,
        captureMode: ScreenshotCaptureMode,
        sourceAppName: String? = nil,
        sourceBundleID: String? = nil,
        sourceWindowTitle: String? = nil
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
                    sourceScreenFrame: screenFrame,
                    captureMode: captureMode,
                    sourceAppName: sourceAppName,
                    sourceBundleID: sourceBundleID,
                    sourceWindowTitle: sourceWindowTitle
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
