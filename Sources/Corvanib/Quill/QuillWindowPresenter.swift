import AppKit
import CorvanibCore
import Foundation

/// Host-side IPC forwarder for the standalone `Quill.app` helper process.
/// Never creates an in-process `NSWindow` and never calls `NSApp.activate` in `Corvanib.app`.
@MainActor
final class QuillWindowPresenter {
    static let shared = QuillWindowPresenter()

    private init() {}

    var isVisible: Bool {
        DockHelperManager.shared.isConnected(.quill)
            || !NSRunningApplication.runningApplications(withBundleIdentifier: WorkspaceSection.quill.helperBundleIdentifier).isEmpty
    }

    var isKeyWindow: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == WorkspaceSection.quill.helperBundleIdentifier
    }

    func show(controller: AppController, from sourceApp: NSRunningApplication? = nil) {
        controller.installQuillIPCIfNeeded()
        DockHelperManager.shared.ensureLaunched(.quill, andSend: .show)
    }

    func focus(controller: AppController, from sourceApp: NSRunningApplication? = nil) {
        controller.installQuillIPCIfNeeded()
        DockHelperManager.shared.ensureLaunched(.quill, andSend: .focus)
    }

    func toggle(controller: AppController) {
        controller.installQuillIPCIfNeeded()
        if isKeyWindow {
            close()
        } else {
            show(controller: controller)
        }
    }

    func close() {
        if DockHelperManager.shared.isConnected(.quill) {
            DockHelperManager.shared.send(.close, to: .quill)
        }
    }
}
