import AppKit
import SwiftUI
import CorvanibCore

@MainActor
final class CorvanibAppDelegate: NSObject, NSApplicationDelegate {
    static weak var activeController: AppController?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Self.activeController?.handleApplicationShouldTerminate(sender) ?? .terminateNow
    }
}

@main
struct CorvanibApp: App {
    @NSApplicationDelegateAdaptor(CorvanibAppDelegate.self) private var appDelegate
    @StateObject private var controller: AppController
    @StateObject private var updates: UpdateController

    init() {
        let bundleMigration = AppBundleMigrator.migrateIfNeededOnLaunch()
        if case .migratedAndRelaunched = bundleMigration {
            exit(0)
        }
        _controller = StateObject(wrappedValue: {
            let appController = AppController(bundleMigration: bundleMigration)
            CorvanibAppDelegate.activeController = appController
            return appController
        }())
        _updates = StateObject(wrappedValue: UpdateController())
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContent(controller: controller, updates: updates)
        } label: {
            MenuBarLabelView(controller: controller)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(controller: controller, updates: updates)
        }
    }
}

private struct MenuBarLabelView: View {
    @ObservedObject var controller: AppController
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        HStack(spacing: 3) {
            Image(nsImage: BrandAssets.menuBarImage(recording: controller.status == .listening))
            #if DEBUG
            Text(verbatim: "dev")
            #endif
        }
        .accessibilityLabel(controller.menuTitle)
        .onAppear {
            controller.openSettingsHandler = { openSettings() }
        }
    }
}
