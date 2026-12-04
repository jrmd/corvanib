import AppKit
import SwiftUI
import CorvanibCore

@main
struct CorvanibApp: App {
    @StateObject private var controller: AppController
    @StateObject private var updates: UpdateController

    init() {
        let bundleMigration = AppBundleMigrator.migrateIfNeededOnLaunch()
        if case .migratedAndRelaunched = bundleMigration {
            exit(0)
        }
        _controller = StateObject(wrappedValue: AppController(bundleMigration: bundleMigration))
        _updates = StateObject(wrappedValue: UpdateController())
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContent(controller: controller, updates: updates)
        } label: {
            HStack(spacing: 3) {
                Image(nsImage: BrandAssets.menuBarImage(recording: controller.status == .listening))
                #if DEBUG
                Text(verbatim: "dev")
                #endif
            }
            .accessibilityLabel(controller.menuTitle)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(controller: controller, updates: updates)
        }
    }
}
