import AppKit
import Combine
import KanonotanKit
import SwiftUI

/// The same program is the app and the `kanonotan` command.
@main enum Main {
    static func main() {
        if ControlCommand.isMeant(by: CommandLine.arguments) {
            exit(ControlCommand.run(CommandLine.arguments, socket: AppModel.controlSocket))
        }
        KanonotanApp.main()
    }
}

struct KanonotanApp: App {
    @NSApplicationDelegateAdaptor private var delegate: Delegate
    @State private var model: AppModel
    @State private var updater: Updater?
    @AppStorage(MenuBarView.key) private var showsMenuBar = true

    init() {
        let model = AppModel(), updater = Updater()
        (_model, _updater) = (State(initialValue: model), State(initialValue: updater))
        (delegate.model, delegate.updater) = (model, updater)
        model.appUpdater = updater
        updater?.isQuiet = { [weak model] in model?.isQuiet ?? true }
        updater?.isAllowed = { UserDefaults.standard.bool(forKey: AppModel.allowsUpdatesKey) }
        updater?.willInstall = { [weak model] in if model?.server.isRunning == true { UserDefaults.standard.set(Date.now, forKey: AppModel.resumesOnceKey) } }
    }

    var body: some Scene {
        Window("Kanonotan", id: "main") {
            BrowserView().environment(model).frame(minWidth: 860, minHeight: 540).onSight { model.sees("main", $0) }
        }
        .defaultSize(width: 1080, height: 720)
        .commands {
            if let updater {
                CommandGroup(after: .appInfo) { Button("Check for Updates…") { updater.check() }.disabled(!updater.canCheck) }
            }
        }
        Window("Requests", id: RequestsView.window) {
            RequestsView().environment(model).onSight { model.sees(RequestsView.window, $0) }
        }
        .defaultSize(width: 940, height: 600)
        // At login the app opens without a window.
        .restorationBehavior(.disabled)
        MenuBarExtra(isInserted: $showsMenuBar) { MenuBarView(app: model) } label: { MenuBarIcon(state: model.server.state) }
        Settings { AccountView(updater: updater).environment(model) }
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    var model: AppModel?
    var updater: Updater?
    private var disks: AnyCancellable?

    /// Not left to the window: at login there may be none.
    func applicationDidFinishLaunching(_ notification: Notification) {
        if Self.isLogin, MenuBarView.isShown { for window in NSApp.windows where window.identifier?.rawValue.hasPrefix("main") == true { window.close() } }
        guard let model else { return }
        let center = NSWorkspace.shared.notificationCenter
        disks = center.publisher(for: NSWorkspace.didMountNotification).merge(with: center.publisher(for: NSWorkspace.didUnmountNotification))
            .receive(on: RunLoop.main).sink { _ in Task { await model.refresh() } }
        Task {
            await model.load()
            model.listen()
            updater?.start()
            // The app may stay open for weeks.
            while true {
                await model.checkSplashIfDue()
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }

    /// Opened by macOS at login, or with `-OpenedAtLogin YES` to try it.
    private static var isLogin: Bool {
        let event = NSAppleEventManager.shared().currentAppleEvent
        return event?.eventID == kAEOpenApplication && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
            || UserDefaults.standard.bool(forKey: "OpenedAtLogin")
    }

    /// With its window closed, the app goes on serving and downloading, and stays at hand in the menu bar.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        guard !MenuBarView.isShown, let model else { return !MenuBarView.isShown }
        return !model.server.isRunning && !model.comparison.isRunning && model.library.current == nil && model.local.copy == nil
    }

    /// The server ends with the app; a download would go on alone.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        model.library.stopAll()
        model.local.cancel()
        model.comparison.cancel()
        Task {
            await model.finishSaving()
            await model.server.stop()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        Task { await model?.refresh() }
    }
}
