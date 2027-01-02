import AppKit
import KanonotanKit
import SwiftUI

/// The server at hand while the window is closed.
struct MenuBarView: View {
    static let key = "menuBar"
    /// Shown unless the user turned it off.
    static var isShown: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }

    @Environment(\.openWindow) private var openWindow
    @AppStorage("port") private var port = 8000
    let app: AppModel

    private var server: ServerController { app.server }

    var body: some View {
        if server.isRunning, let model = server.model { Text(verbatim: model) }
        Text(server.state.title)
        if server.state == .ready, let speed = server.requests.paces.last?.writing, speed > 0 {
            Text("Writes \(speed.formatted(.number.precision(.fractionLength(0)))) tokens/s")
        }
        if server.isRunning || app.computers.count > 1 { Button("Requests…") { open(RequestsView.window) } }
        if server.clientMistake != nil { Button("An app has wrong settings…") { show(.server) } }
        if case .failed = server.state { Button("See Why…") { show(.server) } }
        if app.comparison.isRunning { Button("Comparing two models…") { show(.comparison) } }
        Divider()
        if server.isRunning, !app.comparison.isRunning {
            Button("Stop") { Task { await server.stop() } }.disabled(server.state == .stopping)
        }
        if let last = app.lastModel { Button("Start \(last.title)") { app.start(last, port: port) } }
        if !app.startable.isEmpty {
            Menu(server.isRunning ? "Change Model" : "Start a Model") {
                ForEach(app.startable, id: \.self) { model in
                    Button { app.change(to: model, port: port) } label: { Text(verbatim: model.title) }.disabled(app.isServing(model))
                }
            }
            .disabled(app.comparison.isRunning || app.isChanging || server.state == .stopping)
        }
        if server.isRunning, !app.comparison.isRunning, let model = server.model {
            let profiles = app.profiles(for: model)
            if !profiles.isEmpty {
                // The model starts again with it.
                Picker("Change Profile", selection: Binding { profiles.active } set: { app.restart(with: $0, port: port) }) { ProfileNames(names: profiles.names) }
                    .disabled(app.isChanging || server.state == .stopping)
            }
        }
        if let version = app.splashUpdate { Button("Splash \(version) is available…") { show(.server) } }
        Divider()
        Button("Open Kanonotan") { show(nil) }
        Button("Quit Kanonotan") { NSApp.terminate(nil) }
    }

    private func show(_ page: AppModel.Item?) {
        if let page { app.selection = page }
        open("main")
    }

    private func open(_ window: String) {
        openWindow(id: window)
        NSApp.activate()
    }
}

struct MenuBarIcon: View {
    let state: ServerController.State

    var body: some View {
        if let image = MenuMark.images[mark] { Image(nsImage: image).accessibilityLabel(Text(verbatim: "Kanonotan")).accessibilityValue(Text(state.title)) }
    }

    private var mark: MenuMark {
        switch state {
        case .ready: .ready
        case .starting, .recovering, .stopping: .busy
        case .failed: .failed
        case .stopped: .stopped
        }
    }
}
