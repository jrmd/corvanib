import CoreServices
import CorvanibCore
import Foundation
import ServiceManagement

/// macOS integration for ``AppBundleMigration``: renames a legacy `Murmur.app` bundle before
/// the UI starts, relaunches `Corvanib.app`, and refreshes Launch Services, Spotlight, and Login Items.
enum AppBundleMigrator {
    private static let lsregisterPath = "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister"
    private static let mdimportPath = "/usr/bin/mdimport"
    private static let openPath = "/usr/bin/open"

    private enum RelaunchError: LocalizedError {
        case nonZeroExit(Int32, String)

        var errorDescription: String? {
            switch self {
            case .nonZeroExit(let status, let details):
                details.isEmpty ? "open exited with status \(status)" : "open exited with status \(status): \(details)"
            }
        }
    }

    /// Runs synchronously before `AppController` or `UpdateController` start.
    /// If this returns `.migratedAndRelaunched`, the caller should exit immediately.
    static func migrateIfNeededOnLaunch() -> AppBundleMigration.Outcome {
        #if DEBUG
        return .notNeeded
        #else
        let hadLaunchAtLogin = SMAppService.mainApp.status == .enabled
        let migration = AppBundleMigration { destinationURL, previousBundleURL in
            _ = LSRegisterURL(destinationURL as CFURL, true)

            let process = Process()
            let stderr = Pipe()
            process.executableURL = URL(fileURLWithPath: openPath)
            process.arguments = AppBundleMigration.relaunchArguments(
                destinationURL: destinationURL,
                previousBundleURL: previousBundleURL,
                refreshLoginItem: hadLaunchAtLogin
            )
            process.standardOutput = FileHandle.nullDevice
            process.standardError = stderr
            try process.run()
            process.waitUntilExit()

            if process.terminationStatus != 0 {
                let data = stderr.fileHandleForReading.readDataToEndOfFile()
                let message = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                throw RelaunchError.nonZeroExit(process.terminationStatus, message)
            }
        }
        return migration.migrateIfNeeded(
            bundleURL: Bundle.main.bundleURL,
            isDev: AppStorage.isDevBundle,
            arguments: ProcessInfo.processInfo.arguments
        )
        #endif
    }

    /// Logs migration outcomes and finishes post-rename cleanup inside the newly launched `Corvanib.app`.
    static func completePostMigrationIfNeeded(
        outcome: AppBundleMigration.Outcome,
        arguments: [String] = ProcessInfo.processInfo.arguments,
        currentBundleURL: URL = Bundle.main.bundleURL
    ) {
        switch outcome {
        case .skipped(let reason):
            DiagnosticLog.log(.app, "skipped renaming legacy Murmur.app bundle: \(reason.summary)")
        case .failed(let reason):
            DiagnosticLog.log(.app, "could not rename legacy Murmur.app bundle to Corvanib.app: \(reason)")
        case .notNeeded, .migratedAndRelaunched:
            break
        }

        guard let context = AppBundleMigration.postMigrationContext(from: arguments) else { return }

        DiagnosticLog.log(.app, "migrated app bundle from \(context.previousBundleURL.path) to \(currentBundleURL.path)")

        if context.shouldRefreshLoginItem {
            try? SMAppService.mainApp.unregister()
            do {
                try SMAppService.mainApp.register()
                DiagnosticLog.log(.app, "refreshed Launch at Login registration for renamed bundle")
            } catch {
                DiagnosticLog.log(.app, "could not refresh Launch at Login after bundle rename: \(error.localizedDescription)")
            }
        }

        let previousPath = context.previousBundleURL.path
        let currentPath = currentBundleURL.path
        Task.detached(priority: .utility) {
            refreshSystemCaches(previousBundlePath: previousPath, currentBundlePath: currentPath)
        }
    }

    private static func refreshSystemCaches(previousBundlePath: String, currentBundlePath: String) {
        let fm = FileManager.default
        if fm.isExecutableFile(atPath: lsregisterPath) {
            if !fm.fileExists(atPath: previousBundlePath) {
                runQuietly(executablePath: lsregisterPath, arguments: ["-u", previousBundlePath])
            }
            runQuietly(executablePath: lsregisterPath, arguments: ["-f", currentBundlePath])
        }
        if fm.isExecutableFile(atPath: mdimportPath) {
            runQuietly(executablePath: mdimportPath, arguments: [currentBundlePath])
        }
    }

    private static func runQuietly(executablePath: String, arguments: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            DiagnosticLog.log(.app, "post-rename helper \(URL(fileURLWithPath: executablePath).lastPathComponent) failed: \(error.localizedDescription)")
        }
    }
}
