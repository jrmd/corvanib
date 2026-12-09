import Combine
import CorvanibCore
import Foundation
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
        }
    }

    var isRunningExperimentalBuild: Bool {
        UpdateChannel.isExperimentalVersion(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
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

    func check() { controller.checkForUpdates(nil) }
}
