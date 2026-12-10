import AppKit
import Combine
import CorvanibCore
import Foundation
import Security
import Sparkle

@MainActor
final class UpdateController: ObservableObject {
    /// Sparkle holds `updaterDelegate` weakly, so keep this helper alive on `UpdateController`.
    private final class UpdaterDelegate: NSObject, SPUUpdaterDelegate {
        var channel: UpdateChannel

        init(channel: UpdateChannel) {
            self.channel = channel
        }

        func allowedChannels(for updater: SPUUpdater) -> Set<String> {
            channel.allowedSparkleChannels
        }
    }

    private let delegate: UpdaterDelegate
    private let controller: SPUStandardUpdaterController
    private var observations = Set<AnyCancellable>()
    @Published private(set) var canCheck = false
    @Published private(set) var lastChecked: Date?
    @Published var automaticallyChecks = false {
        didSet {
            if controller.updater.automaticallyChecksForUpdates != automaticallyChecks {
                controller.updater.automaticallyChecksForUpdates = automaticallyChecks
            }
        }
    }
    @Published var channel: UpdateChannel {
        didSet {
            guard channel != oldValue else { return }
            channel.save()
            delegate.channel = channel
            revertError = nil
            if isRunningExperimentalBuild && channel == .stable {
                Task { await refreshStableRevert() }
            } else {
                availableStableRevert = nil
            }
        }
    }

    /// Latest stable release available to revert to when running an experimental build on the `.stable` channel.
    @Published private(set) var availableStableRevert: AppcastRelease?
    @Published private(set) var isCheckingRevert = false
    @Published private(set) var isReverting = false
    @Published private(set) var revertStatus: String?
    @Published private(set) var revertError: String?

    var isRunningExperimentalBuild: Bool {
        UpdateChannel.isExperimentalVersion(currentShortVersion)
    }

    private var currentShortVersion: String? {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    private var currentBuildVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
    }

    init() {
        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let initialChannel = UpdateChannel.load(bundleShortVersion: shortVersion)
        let delegate = UpdaterDelegate(channel: initialChannel)
        self.delegate = delegate
        self.channel = initialChannel
        #if DEBUG
        // The dev build never checks for updates, so a published release can't replace it.
        self.controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: delegate, userDriverDelegate: nil)
        #else
        self.controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: delegate, userDriverDelegate: nil)
        #endif
        let updater = controller.updater
        updater.publisher(for: \.canCheckForUpdates).receive(on: RunLoop.main).assign(to: &$canCheck)
        updater.publisher(for: \.lastUpdateCheckDate).receive(on: RunLoop.main).assign(to: &$lastChecked)
        updater.publisher(for: \.automaticallyChecksForUpdates).receive(on: RunLoop.main).assign(to: &$automaticallyChecks)
    }

    func check() {
        guard !isReverting else { return }
        if isRunningExperimentalBuild && channel == .stable {
            Task { await checkStableRevertOrUpdate() }
        } else {
            controller.checkForUpdates(nil)
        }
    }

    /// Quietly checks the appcast so Settings › About can offer a direct Revert button when switched to Stable.
    func refreshStableRevert() async {
        guard canCheck, isRunningExperimentalBuild, channel == .stable, !isCheckingRevert, !isReverting else { return }
        isCheckingRevert = true
        defer { isCheckingRevert = false }
        guard let releases = try? await fetchAppcastReleases() else { return }
        switch AppcastFeed.stableRevertDecision(in: releases, currentBuild: currentBuildVersion, currentShortVersion: currentShortVersion) {
        case .revertAvailable(let release):
            availableStableRevert = release
        case .useSparkle, .noStableRelease:
            availableStableRevert = nil
        }
    }

    func promptStableRevert(_ release: AppcastRelease) {
        guard !isReverting else { return }
        NSApp.activate(ignoringOtherApps: true)
        let current = currentShortVersion ?? currentBuildVersion
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(localized: "Revert to Stable \(release.shortVersion)?", comment: "Confirmation dialog title when reverting from an experimental build to the latest stable release.")
        alert.informativeText = String(localized: "You’re running experimental build \(current). Corvanib will download, verify, and relaunch into stable release \(release.shortVersion).", comment: "Confirmation dialog message explaining the revert from experimental to stable.")
        alert.addButton(withTitle: String(localized: "Revert & Relaunch", comment: "Primary button that downloads and installs the stable build."))
        alert.addButton(withTitle: String(localized: "Cancel", comment: "Button that cancels reverting to the stable build."))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { await performStableRevert(release) }
    }

    // MARK: Internals

    private func checkStableRevertOrUpdate() async {
        guard canCheck, !isCheckingRevert, !isReverting else { return }
        revertError = nil
        isCheckingRevert = true
        defer { isCheckingRevert = false }
        do {
            let releases = try await fetchAppcastReleases()
            switch AppcastFeed.stableRevertDecision(in: releases, currentBuild: currentBuildVersion, currentShortVersion: currentShortVersion) {
            case .useSparkle:
                availableStableRevert = nil
                controller.checkForUpdates(nil)
            case .revertAvailable(let release):
                availableStableRevert = release
                promptStableRevert(release)
            case .noStableRelease:
                availableStableRevert = nil
                controller.checkForUpdates(nil)
            }
        } catch {
            // Fall back to Sparkle's own error presentation if the feed could not be fetched.
            controller.checkForUpdates(nil)
        }
    }

    private func fetchAppcastReleases() async throws -> [AppcastRelease] {
        guard let urlString = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              let url = URL(string: urlString), url.scheme?.lowercased() == "https" else {
            throw RevertError.invalidFeedURL
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw RevertError.downloadFailed
        }
        return AppcastFeed.parse(data)
    }

    /// Downloads, cryptographically verifies (Ed25519 + codesign + bundle ID + Team ID), and swaps in the stable app bundle.
    private func performStableRevert(_ release: AppcastRelease) async {
        guard !isReverting else { return }
        isReverting = true
        revertError = nil
        revertStatus = String(localized: "Downloading Corvanib \(release.shortVersion)…", comment: "Progress label while downloading the stable release to revert to.")
        defer {
            isReverting = false
            revertStatus = nil
        }

        let stagingRoot = FileManager.default.temporaryDirectory.appendingPathComponent("corvanib-revert-\(UUID().uuidString)", isDirectory: true)
        do {
            guard release.downloadURL.scheme?.lowercased() == "https" else { throw RevertError.invalidDownloadURL }
            guard let publicKey = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
                  let signature = release.edSignature, !signature.isEmpty else {
                throw RevertError.missingSignature
            }

            try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
            let (downloadedURL, response) = try await URLSession.shared.download(from: release.downloadURL)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw RevertError.downloadFailed
            }

            let zipURL = stagingRoot.appendingPathComponent("Corvanib-\(release.shortVersion).zip")
            try FileManager.default.moveItem(at: downloadedURL, to: zipURL)

            revertStatus = String(localized: "Verifying signature…", comment: "Progress label while verifying the downloaded stable release.")
            let archiveData = try Data(contentsOf: zipURL, options: .mappedIfSafe)
            guard AppcastFeed.verifyEd25519Signature(signature, publicKeyBase64: publicKey, data: archiveData) else {
                throw RevertError.signatureInvalid
            }

            let extractDir = stagingRoot.appendingPathComponent("extracted", isDirectory: true)
            try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
            try await runProcess("/usr/bin/ditto", arguments: ["-x", "-k", zipURL.path, extractDir.path])

            let contents = try FileManager.default.contentsOfDirectory(at: extractDir, includingPropertiesForKeys: nil)
            guard let extractedApp = contents.first(where: { $0.pathExtension == "app" }) else {
                throw RevertError.appNotFoundInArchive
            }

            guard let extractedBundle = Bundle(url: extractedApp),
                  let expectedBundleID = Bundle.main.bundleIdentifier,
                  extractedBundle.bundleIdentifier == expectedBundleID,
                  (extractedBundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String) == release.version else {
                throw RevertError.bundleMismatch
            }

            try await runProcess("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", extractedApp.path])
            if let currentTeam = Self.teamIdentifier(for: Bundle.main.bundleURL),
               let extractedTeam = Self.teamIdentifier(for: extractedApp),
               currentTeam != extractedTeam {
                throw RevertError.signatureInvalid
            }

            revertStatus = String(localized: "Installing Corvanib \(release.shortVersion)…", comment: "Progress label right before relaunching into the stable release.")
            let destinationApp = Bundle.main.bundleURL
            let destinationParent = destinationApp.deletingLastPathComponent()

            // Ensure the stable preference is saved before quitting so the relaunched stable app stays on Stable.
            UpdateChannel.stable.save()
            UserDefaults.standard.synchronize()

            guard FileManager.default.isWritableFile(atPath: destinationParent.path) else {
                // App is in a read-only location (e.g. DMG or non-admin folder): reveal the verified app so the user can drag it in.
                NSWorkspace.shared.activateFileViewerSelecting([extractedApp])
                revertError = String(localized: "Corvanib can’t replace itself in \(destinationParent.path). Drag the verified app from Finder into Applications.", comment: "Error shown when reverting to stable cannot write to the current app folder.")
                return
            }

            DiagnosticLog.log(.app, "reverting to stable \(release.shortVersion) (\(release.version))")
            try launchSwapHelper(
                pid: ProcessInfo.processInfo.processIdentifier,
                sourceApp: extractedApp,
                destinationApp: destinationApp,
                stagingRoot: stagingRoot
            )
            NSApp.terminate(nil)
        } catch {
            try? FileManager.default.removeItem(at: stagingRoot)
            DiagnosticLog.log(.app, "stable revert failed: \(error.localizedDescription)")
            revertError = error.localizedDescription
        }
    }

    private func launchSwapHelper(pid: Int32, sourceApp: URL, destinationApp: URL, stagingRoot: URL) throws {
        let backupApp = destinationApp.deletingLastPathComponent()
            .appendingPathComponent(".\(destinationApp.lastPathComponent).revert-backup-\(UUID().uuidString)")
        let script = """
        PID="$1"
        SRC="$2"
        DST="$3"
        BAK="$4"
        STAGE="$5"
        i=0
        while kill -0 "$PID" 2>/dev/null && [ $i -lt 150 ]; do
            sleep 0.1
            i=$((i + 1))
        done
        if mv "$DST" "$BAK"; then
            if mv "$SRC" "$DST"; then
                rm -rf "$BAK" "$STAGE"
                xattr -dr com.apple.quarantine "$DST" 2>/dev/null || true
                /usr/bin/open -n "$DST"
            else
                mv "$BAK" "$DST" 2>/dev/null || true
                rm -rf "$STAGE"
            fi
        else
            rm -rf "$STAGE"
        fi
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "corvanib-revert", "\(pid)", sourceApp.path, destinationApp.path, backupApp.path, stagingRoot.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    private func runProcess(_ executable: String, arguments: [String]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                    process.waitUntilExit()
                    if process.terminationStatus == 0 {
                        continuation.resume()
                    } else {
                        continuation.resume(throwing: RevertError.verificationFailed)
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func teamIdentifier(for bundleURL: URL) -> String? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return nil }
        return dict[kSecCodeInfoTeamIdentifier as String] as? String
    }

    private enum RevertError: LocalizedError {
        case invalidFeedURL, invalidDownloadURL, downloadFailed, missingSignature, signatureInvalid, appNotFoundInArchive, bundleMismatch, verificationFailed

        var errorDescription: String? {
            switch self {
            case .invalidFeedURL, .invalidDownloadURL:
                String(localized: "The update URL isn’t valid.", comment: "Error when reverting to stable fails because of an invalid URL.")
            case .downloadFailed:
                String(localized: "Couldn’t download the stable release. Check your internet connection and try again.", comment: "Error when downloading the stable release fails.")
            case .missingSignature, .signatureInvalid, .verificationFailed:
                String(localized: "The downloaded release couldn’t be verified.", comment: "Error when signature or code-signing verification fails during a stable revert.")
            case .appNotFoundInArchive, .bundleMismatch:
                String(localized: "The downloaded archive didn’t contain a matching Corvanib release.", comment: "Error when the downloaded archive doesn't match Corvanib's bundle identifier or build.")
            }
        }
    }
}
