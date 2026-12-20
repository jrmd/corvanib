import AppKit
import SwiftUI
import CorvanibCore

@MainActor
final class CorvanibRuntime: ObservableObject {
    static let shared = CorvanibRuntime()

    @Published private(set) var controller: AppController?
    @Published private(set) var updates: UpdateController?

    private init() {}

    func start(bundleMigration: AppBundleMigration.Outcome) {
        guard controller == nil else { return }
        let appController = AppController(bundleMigration: bundleMigration)
        let updateController = UpdateController()
        controller = appController
        updates = updateController
        CorvanibAppDelegate.activeController = appController
        MenuBarController.shared.start(controller: appController, updates: updateController)
    }
}

@MainActor
final class CorvanibAppDelegate: NSObject, NSApplicationDelegate {
    static weak var activeController: AppController?
    static var pendingBundleMigration: AppBundleMigration.Outcome = .notNeeded

    func applicationDidFinishLaunching(_ notification: Notification) {
        if NSApp.activationPolicy() != .accessory {
            NSApp.setActivationPolicy(.accessory)
        }
        CorvanibRuntime.shared.start(bundleMigration: Self.pendingBundleMigration)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Self.activeController?.handleApplicationShouldTerminate(sender) ?? .terminateNow
    }
}

@main
struct CorvanibApp: App {
    @NSApplicationDelegateAdaptor(CorvanibAppDelegate.self) private var appDelegate
    @ObservedObject private var runtime = CorvanibRuntime.shared

    init() {
        let bundleMigration = AppBundleMigrator.migrateIfNeededOnLaunch()
        if case .migratedAndRelaunched = bundleMigration {
            exit(0)
        }
        CorvanibAppDelegate.pendingBundleMigration = bundleMigration
    }

    var body: some Scene {
        Settings {
            if let controller = runtime.controller, let updates = runtime.updates {
                SettingsView(controller: controller, updates: updates)
            }
        }
    }
}
