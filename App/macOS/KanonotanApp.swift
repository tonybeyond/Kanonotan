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
    @State private var model = AppModel()
    @State private var updater = Updater()
    @AppStorage(MenuBarView.key) private var showsMenuBar = true

    private static let disks = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)
        .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)).receive(on: RunLoop.main)

    var body: some Scene {
        Window("Kanonotan", id: "main") {
            BrowserView().environment(model).frame(minWidth: 860, minHeight: 540)
                .task { delegate.model = model; await model.load(); model.listen(); updater?.start() }
                .onReceive(Self.disks) { _ in Task { await model.refresh() } }
        }
        .defaultSize(width: 1080, height: 720)
        .commands {
            if let updater {
                CommandGroup(after: .appInfo) { Button("Check for Updates…") { updater.check() }.disabled(!updater.canCheck) }
            }
        }
        MenuBarExtra(isInserted: $showsMenuBar) { MenuBarView(app: model) } label: { MenuBarIcon(state: model.server.state) }
        Settings { AccountView(updater: updater).environment(model) }
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    var model: AppModel?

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
