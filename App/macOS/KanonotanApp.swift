import AppKit
import SwiftUI

@main struct KanonotanApp: App {
    @NSApplicationDelegateAdaptor private var delegate: Delegate
    @State private var model = AppModel()

    var body: some Scene {
        Window("Kanonotan", id: "main") {
            BrowserView().environment(model).frame(minWidth: 860, minHeight: 540)
                .task { delegate.model = model; await model.load() }
        }
        .defaultSize(width: 1080, height: 720)
        Settings { AccountView().environment(model) }
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    var model: AppModel?

    /// With its window closed, the app goes on serving and downloading.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        guard let model else { return true }
        return !model.server.isRunning && model.library.current == nil
    }

    /// The server ends with the app; a download would go on alone.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        model.library.stopAll()
        guard model.server.isRunning else { return .terminateNow }
        Task {
            await model.server.stop()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        Task { await model?.refresh() }
    }
}
