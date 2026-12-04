import AppKit
import CorvanibCore
import UniformTypeIdentifiers

/// Starts the local diagnostic log and lets the user hand it to whoever is fixing a crash. Nothing is sent anywhere.
@MainActor
enum Diagnostics {
    /// One folder per app, so the dev build never shares a session marker with the released one.
    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/\(ProcessInfo.processInfo.processName)", isDirectory: true)
    }

    static var appSummary: String {
        let info = Bundle.main.infoDictionary
        return "\(ProcessInfo.processInfo.processName) \(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }

    static func start() {
        DiagnosticLog.shared.beginSession(directory: directory, summary: appSummary, header: DiagnosticLog.systemHeader(appSummary: appSummary))
    }

    static func end() { DiagnosticLog.shared.endSession() }

    static func revealLog() {
        let log = DiagnosticLog.shared.logURL ?? directory.appendingPathComponent("corvanib.log")
        if FileManager.default.fileExists(atPath: log.path) { NSWorkspace.shared.activateFileViewerSelecting([log]) }
        else { NSWorkspace.shared.open(directory) }
    }

    /// Saves the log and any recent crash reports as one text file the user can attach to a message.
    static func export() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "Corvanib Diagnostics.txt"
        panel.message = String(localized: "The file includes local app events and crash summaries for this build. Review it before sharing.", comment: "Message in the save panel when exporting the diagnostic log.")
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try DiagnosticLog.shared.exportReport().write(to: url, atomically: true, encoding: .utf8)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch { NSAlert(error: error).runModal() }
    }
}
