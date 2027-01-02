import Foundation
import KanonotanKit
import Observation
import Sparkle

/// Updates of the app through Sparkle. The feed and the disk images are signed, no profile of the Mac is sent, and
/// Sparkle asks before it starts looking by itself.
@Observable final class Updater {
    private(set) var canCheck = false
    private(set) var lastCheck: Date?
    private(set) var checksAlone = false
    private(set) var installsAlone = false
    /// Of an update that another Mac of the swarm asked for.
    fileprivate(set) var remote = SwarmUpdate.Step.idle

    @ObservationIgnored private let updater: SPUUpdater
    @ObservationIgnored private let driver: Driver
    @ObservationIgnored private var isStarted = false
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    /// Whether nothing would be lost if the app quit now.
    @ObservationIgnored var isQuiet: () -> Bool = { true }
    /// Whether the user still lets the other Macs ask.
    @ObservationIgnored var isAllowed: () -> Bool = { true }
    /// Just before such an update has the app quit.
    @ObservationIgnored var willInstall: () -> Void = {}

    /// Nil when the build names no feed, as builds from source do: they contact nobody.
    init?(bundle: Bundle = .main) {
        guard let feed = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String, !feed.isEmpty else { return nil }
        driver = Driver(standard: SPUStandardUserDriver(hostBundle: bundle, delegate: nil))
        updater = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: driver, delegate: driver)
        driver.owner = self
        refresh()
        // Sparkle changes these on the main thread.
        let changed: @Sendable () -> Void = { [weak self] in MainActor.assumeIsolated { self?.refresh() } }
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
        do { try updater.start(); isStarted = true } catch { NSLog("Kanonotan: no updates: %@", error.localizedDescription) }
        refresh()
    }

    func check() { if !driver.isRemote { updater.checkForUpdates() } }

    /// Installs the latest version with no question, once nothing would be lost. False while another check runs.
    /// The version and where it comes from are those of this Mac: who asks chooses neither.
    func updateFromAfar() -> Bool {
        if driver.isRemote { return true }
        // Its window waits for somebody, who may be away.
        if driver.takeOver() { return true }
        guard isStarted, updater.canCheckForUpdates, !updater.sessionInProgress else { return false }
        (driver.isRemote, remote) = (true, .checking)
        updater.checkForUpdates()
        return true
    }

    func setChecksAlone(_ on: Bool) {
        updater.automaticallyChecksForUpdates = on
        refresh()
    }

    /// Sparkle then installs an update when the app quits, so a model that runs is never stopped for it.
    func setInstallsAlone(_ on: Bool) {
        updater.automaticallyDownloadsUpdates = on
        refresh()
    }

    fileprivate func refresh() {
        canCheck = updater.canCheckForUpdates && !driver.isRemote
        lastCheck = updater.lastUpdateCheckDate
        checksAlone = updater.automaticallyChecksForUpdates
        installsAlone = updater.automaticallyDownloadsUpdates
    }

    fileprivate enum Wait { case quiet, tooLong, notAllowed }

    /// Quiet for a few seconds in a row, as an agent asks again soon after an answer. Gives up after an hour. Nil once cancelled.
    fileprivate func waitForQuiet() async -> Wait? {
        let end = ContinuousClock.now + .seconds(3600)
        var calm = 0
        while ContinuousClock.now < end {
            guard isAllowed() else { return .notAllowed }
            calm = isQuiet() ? calm + 1 : 0
            if calm >= 4 { return .quiet }
            do { try await Task.sleep(for: .seconds(1)) } catch { return nil }
        }
        return .tooLong
    }
}

/// The windows of Sparkle, but for an update asked from another Mac: nobody is there to answer them.
private final class Driver: NSObject, SPUUserDriver, SPUUpdaterDelegate {
    private let standard: SPUStandardUserDriver
    weak var owner: Updater?
    var isRemote = false { didSet { if isRemote != oldValue { owner?.refresh() } } }
    private var expected: UInt64 = 0
    private var received: UInt64 = 0
    private var waiting: Task<Void, Never>?
    /// What a window of Sparkle asks now, answered as another Mac wants it.
    private var pending: (() -> Void)?

    init(standard: SPUStandardUserDriver) { self.standard = standard }

    private func tell(_ step: SwarmUpdate.Step) { if owner?.remote != step { owner?.remote = step } }

    /// Closes the window that waits for an answer, and goes on without it. False when there is none.
    func takeOver() -> Bool {
        guard let pending else { return false }
        self.pending = nil
        standard.dismissUpdateInstallation()
        isRemote = true
        pending()
        return true
    }

    /// The answer of the window, unless another Mac came first: Sparkle takes one only.
    private func shared(_ reply: @escaping (SPUUserUpdateChoice) -> Void, remotely: @escaping () -> Void) -> (SPUUserUpdateChoice) -> Void {
        pending = remotely
        return { [weak self] choice in
            guard let self, pending != nil else { return }
            pending = nil
            reply(choice)
        }
    }

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) { standard.show(request, reply: reply) }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        if !isRemote { standard.showUserInitiatedUpdateCheck(cancellation: cancellation) }
    }

    func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        guard isRemote else {
            return standard.showUpdateFound(with: item, state: state, reply: shared(reply) { [weak self] in self?.found(item, state.stage, reply) })
        }
        found(item, state.stage, reply)
    }

    private func found(_ item: SUAppcastItem, _ stage: SPUUserUpdateStage, _ reply: @escaping (SPUUserUpdateChoice) -> Void) {
        // Only a page to read, with nothing to install.
        if item.isInformationOnlyUpdate { tell(.failed(item.displayVersionString)); return reply(.dismiss) }
        // Downloaded before, it would install at once.
        if stage == .installing { install(reply, otherwise: .dismiss) } else { tell(.downloading(nil)); reply(.install) }
    }

    func showUpdateReleaseNotes(with data: SPUDownloadData) { if !isRemote { standard.showUpdateReleaseNotes(with: data) } }
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) { if !isRemote { standard.showUpdateReleaseNotesFailedToDownloadWithError(error) } }

    func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        guard isRemote else { return standard.showUpdateNotFoundWithError(error, acknowledgement: acknowledgement) }
        tell(.upToDate)
        acknowledgement()
    }

    func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        guard isRemote else { return standard.showUpdaterError(error, acknowledgement: acknowledgement) }
        tell(.failed(String(error.localizedDescription.prefix(300))))
        acknowledgement()
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        guard isRemote else { return standard.showDownloadInitiated(cancellation: cancellation) }
        (expected, received) = (0, 0)
        tell(.downloading(nil))
    }

    func showDownloadDidReceiveExpectedContentLength(_ length: UInt64) {
        if isRemote { expected = length } else { standard.showDownloadDidReceiveExpectedContentLength(length) }
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        guard isRemote else { return standard.showDownloadDidReceiveData(ofLength: length) }
        received += length
        if expected > 0 { tell(.downloading((Double(received) / Double(expected) * 20).rounded(.down) / 20)) }
    }

    func showDownloadDidStartExtractingUpdate() { if !isRemote { standard.showDownloadDidStartExtractingUpdate() } }
    func showExtractionReceivedProgress(_ progress: Double) { if !isRemote { standard.showExtractionReceivedProgress(progress) } }

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        // Skipped here, it is not installed at the next quit either.
        if isRemote { install(reply, otherwise: .skip) } else {
            standard.showReady(toInstallAndRelaunch: shared(reply) { [weak self] in self?.install(reply, otherwise: .dismiss) })
        }
    }

    /// `otherwise` is the answer when the user no longer allows it.
    private func install(_ reply: @escaping (SPUUserUpdateChoice) -> Void, otherwise: SPUUserUpdateChoice) {
        tell(.waiting)
        waiting = Task {
            guard let owner, let wait = await owner.waitForQuiet(), !Task.isCancelled else { return }
            switch wait {
            case .quiet:
                tell(.installing)
                owner.willInstall()
                reply(.install)
            case .tooLong: tell(.gaveUp); reply(.dismiss)
            case .notAllowed: tell(.idle); reply(otherwise)
            }
        }
    }

    func showInstallingUpdate(withApplicationTerminated isOver: Bool, retryTerminatingApplication retry: @escaping () -> Void) {
        if !isRemote { standard.showInstallingUpdate(withApplicationTerminated: isOver, retryTerminatingApplication: retry) }
    }

    func showUpdateInstalledAndRelaunched(_ isRelaunched: Bool, acknowledgement: @escaping () -> Void) {
        if isRemote { acknowledgement() } else { standard.showUpdateInstalledAndRelaunched(isRelaunched, acknowledgement: acknowledgement) }
    }

    func dismissUpdateInstallation() { if !isRemote { standard.dismissUpdateInstallation() } }
    func showUpdateInFocus() { if !isRemote { standard.showUpdateInFocus() } }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor check: SPUUpdateCheck, error: (any Error)?) {
        pending = nil
        waiting?.cancel()
        waiting = nil
        guard isRemote else { return }
        isRemote = false
        // Ended with no word of it.
        switch owner?.remote { case .checking, .downloading, .installing, .waiting: tell(error.map { .failed(String($0.localizedDescription.prefix(300))) } ?? .idle); default: break }
    }
}
