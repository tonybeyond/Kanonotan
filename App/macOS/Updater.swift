import Foundation
import Observation
import Sparkle

/// Updates of the app through Sparkle. The feed and the disk images are signed, no profile of the Mac is sent, and
/// Sparkle asks before it starts looking by itself.
@Observable final class Updater {
    private(set) var canCheck = false
    private(set) var lastCheck: Date?
    private(set) var checksAlone = false
    private(set) var installsAlone = false

    @ObservationIgnored private let controller: SPUStandardUpdaterController
    @ObservationIgnored private var isStarted = false
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    /// Nil when the build names no feed, as builds from source do: they contact nobody.
    init?(bundle: Bundle = .main) {
        guard let feed = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String, !feed.isEmpty else { return nil }
        controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
        refresh()
        // Sparkle changes these on the main thread.
        let changed: @Sendable () -> Void = { [weak self] in MainActor.assumeIsolated { self?.refresh() } }
        let updater = controller.updater
        observations = [
            updater.observe(\.canCheckForUpdates) { _, _ in changed() },
            updater.observe(\.lastUpdateCheckDate) { _, _ in changed() },
            updater.observe(\.automaticallyChecksForUpdates) { _, _ in changed() },
            updater.observe(\.automaticallyDownloadsUpdates) { _, _ in changed() },
        ]
    }

    /// Once the app is ready: Sparkle may ask its question at once, and the app would wait for the answer to open.
    func start() {
        guard !isStarted else { return }
        isStarted = true
        controller.startUpdater()
        refresh()
    }

    func check() { controller.updater.checkForUpdates() }

    func setChecksAlone(_ on: Bool) {
        controller.updater.automaticallyChecksForUpdates = on
        refresh()
    }

    /// Sparkle then installs an update when the app quits, so a model that runs is never stopped for it.
    func setInstallsAlone(_ on: Bool) {
        controller.updater.automaticallyDownloadsUpdates = on
        refresh()
    }

    private func refresh() {
        let updater = controller.updater
        canCheck = updater.canCheckForUpdates
        lastCheck = updater.lastUpdateCheckDate
        checksAlone = updater.automaticallyChecksForUpdates
        installsAlone = updater.automaticallyDownloadsUpdates
    }
}
