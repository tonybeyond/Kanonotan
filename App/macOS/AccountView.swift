import AppKit
import KanonotanKit
import SwiftUI

/// The settings of the app itself; those of a model are on its page.
struct AccountView: View {
    let updater: Updater?
    @Environment(AppModel.self) private var app
    @State private var token = ""
    @State private var message: String?
    @State private var checking = false

    var body: some View {
        Form {
            Section {
                if app.hasToken {
                    LabeledContent("Token") { Label("Saved in the keychain", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                    Button("Remove Token", role: .destructive) {
                        do { try app.disconnect(); message = nil } catch { message = AppModel.words(error) }
                    }
                } else {
                    SecureField("Token", text: $token, prompt: Text(verbatim: "hf_…")).onSubmit(connect)
                    HStack {
                        Button("Check and Save", action: connect).disabled(checking || token.isEmpty)
                        if checking { ProgressView().controlSize(.small) }
                    }
                }
                if let message { Text(message).foregroundStyle(.secondary) }
            } header: {
                Text(verbatim: "Hugging Face")
            } footer: {
                Text("A token with read access is enough. It is only sent to huggingface.co.")
            }
            FolderSettings()
            KeptCacheSettings()
            StartupSettings()
            MenuBarSettings()
            NoticeSettings()
            CommandSettings()
            SplashSettings()
            LlamaSettings()
            if let updater { UpdateSettings(updater: updater) }
        }
        .formStyle(.grouped)
        .frame(width: 560)
        .frame(minHeight: 420, idealHeight: 560)
    }

    private func connect() {
        // The Return key comes here too.
        guard !checking, !token.isEmpty else { return }
        checking = true
        Task {
            defer { checking = false }
            do {
                let name = try await app.connect(token)
                token = ""
                message = String(localized: "Connected as \(name).")
            } catch { message = AppModel.words(error) }
        }
    }
}

private struct UpdateSettings: View {
    let updater: Updater

    var body: some View {
        Section {
            Toggle("Look for updates once a day", isOn: Binding { updater.checksAlone } set: { updater.setChecksAlone($0) })
            Toggle("Install them when Kanonotan quits", isOn: Binding { updater.installsAlone } set: { updater.setInstallsAlone($0) })
                .disabled(!updater.checksAlone)
            LabeledContent("Last check") {
                if let date = updater.lastCheck { Text(date, format: .dateTime.day().month().hour().minute()) } else { Text("Never").foregroundStyle(.secondary) }
                Button("Check Now") { updater.check() }.disabled(!updater.canCheck)
            }
        } header: {
            Text("Updates")
        } footer: {
            Text("An update never stops a model by itself: Kanonotan installs it when you quit, or when you ask.")
        }
    }
}

private struct MenuBarSettings: View {
    @AppStorage(MenuBarView.key) private var isShown = true

    var body: some View {
        Section {
            Toggle("Show Kanonotan in the menu bar", isOn: $isShown)
        } footer: {
            Text("Start, change or stop a model there. Kanonotan then stays open when you close its window.")
        }
    }
}

private struct CommandSettings: View {
    @Environment(AppModel.self) private var app
    @State private var agent = Agent.claude

    private var installation: String? {
        guard let program = Bundle.main.executablePath, let homebrew = SplashRuntime.homebrew() else { return nil }
        return "ln -sf \(Shell.quoted(program)) \(Shell.quoted(homebrew.deletingLastPathComponent().appending(path: "kanonotan").path))"
    }

    var body: some View {
        Section {
            if let installation {
                LabeledContent("To install it") {
                    Text(verbatim: installation).font(.callout.monospaced()).textSelection(.enabled).lineLimit(3).multilineTextAlignment(.leading)
                    CopyButton(title: "Copy", text: installation)
                }
            }
            if let program = Bundle.main.executablePath {
                let line = agent.toolsCommand(program: program)
                Picker("Agent to give these tools to (MCP)", selection: $agent) { ForEach(Agent.allCases) { Text(verbatim: $0.title).tag($0) } }
                LabeledContent("To add them to \(agent.title)") {
                    Text(verbatim: line).font(.callout.monospaced()).textSelection(.enabled).lineLimit(3).multilineTextAlignment(.leading)
                    CopyButton(title: "Copy", text: line)
                }
            }
            if let problem = app.controlProblem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
        } header: {
            Text("Command for your agents")
        } footer: {
            Text("With the `kanonotan` command, an agent can list your models and compare two of them while Kanonotan is open. With MCP, it also sees your computers, their names, models and load, and can ask them a question. It never stops or changes a model that runs.")
        }
    }
}

private struct FolderSettings: View {
    @Environment(AppModel.self) private var app
    @State private var choosing = false
    @State private var adding = false

    var body: some View {
        Section {
            LabeledContent("Your models folder") {
                if let folder = app.local.destination {
                    Text(verbatim: (folder.path as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.head).help(Text(verbatim: folder.path))
                } else {
                    Text("None").foregroundStyle(.secondary)
                }
                Button("Choose…") { choosing = true }
                if app.local.destination != nil {
                    Button("Forget This Folder", systemImage: "minus.circle") { Task { await app.local.setDestination(nil) } }.labelStyle(.iconOnly).buttonStyle(.plain)
                        .help("Forget this folder. Its files stay.")
                }
            }
            .disabled(app.local.copy != nil)
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result { Task { await app.local.setDestination(url) } }
            }
        } header: {
            Text("Copies")
        } footer: {
            Text("Models you copy or move go there. Downloads stay in the Hugging Face cache, where Splash keeps them.")
        }
        Section {
            ForEach(app.local.places) { place in
                LabeledContent {
                    Button("Show in Finder", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([place.folder]) }
                        .labelStyle(.iconOnly).buttonStyle(.plain).disabled(!place.exists).help("Show in Finder")
                    if app.local.isChosen(place) {
                        Button("Stop Showing This Folder", systemImage: "minus.circle") { Task { await app.local.remove(place) } }
                            .labelStyle(.iconOnly).buttonStyle(.plain).help("Stop showing this folder. Its files stay.")
                    }
                } label: {
                    Text(verbatim: place.title)
                    Text(verbatim: (place.folder.path as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.head)
                    if let disk = place.missingDisk {
                        Text("The disk “\(disk)” is not connected.").foregroundStyle(.orange)
                    } else if !place.exists {
                        Text("This folder is missing.").foregroundStyle(.orange)
                    }
                }
            }
            Button("Add a Folder of Models…") { adding = true }
                .fileImporter(isPresented: $adding, allowedContentTypes: [.folder]) { result in
                    if case .success(let url) = result { Task { await app.local.add(url) } }
                }
        } header: {
            Text("Folders searched for models")
        } footer: {
            Text("Those of Splash, Ollama and LM Studio are found by themselves in their usual places.")
        }
    }
}
