import AppKit
import KanonotanKit
import SwiftUI

struct SplashSettings: View {
    @Environment(AppModel.self) private var app
    @AppStorage(AppModel.checksSplashKey) private var checks = false

    var body: some View {
        if app.runtime != nil {
            Section {
                LabeledContent("Installed version") {
                    if let version = app.splashVersion { Text(verbatim: version) } else { Text("Unknown").foregroundStyle(.secondary) }
                    Button("Check Now") { Task { await app.checkSplash() } }.disabled(app.checkingSplash == .running)
                }
                switch app.checkingSplash {
                case .running: ProgressView().controlSize(.small)
                case .failed(let reason): Label(reason, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                case .idle: if app.splashLatest != nil, app.splashUpdate == nil { Text("Splash is up to date.").foregroundStyle(.secondary) }
                }
                SplashUpdate()
                Toggle("Look for a new version once a day", isOn: $checks).onChange(of: checks) { if checks { Task { await app.checkSplash() } } }
            } header: {
                Text(verbatim: "Splash")
            } footer: {
                Text("Kanonotan then asks GitHub, where Homebrew finds Splash. It sends nothing about you or your models.")
            }
        }
    }
}

/// Shown only when Homebrew has a newer Splash.
struct SplashUpdate: View {
    @Environment(AppModel.self) private var app
    @State private var problem: String?

    private var busy: Bool { !app.canStart || app.library.current != nil }

    var body: some View {
        if let version = app.splashUpdate, let homebrew = SplashRuntime.homebrew() {
            LabeledContent {
                Button("Update in Terminal") { update(homebrew) }.disabled(busy)
            } label: {
                Label("Splash \(version) is available.", systemImage: "shippingbox")
                if busy { Text("Stop the model, or wait for the download, before you update.") }
                else if SplashRelease.isNewer(version, than: SplashRelease.tried) { Text("Kanonotan was tried with Splash \(SplashRelease.tried): with a newer one, some things may behave differently.") }
            }
            if let problem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
        }
    }

    private func update(_ homebrew: URL) {
        do { problem = NSWorkspace.shared.open(try app.updater(homebrew)) ? nil : String(localized: "No app opens terminal scripts on this Mac.") } catch { problem = AppModel.words(error) }
    }
}
