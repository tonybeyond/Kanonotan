import AppKit
import KanonotanKit
import SwiftUI

extension ServerController.State {
    var title: LocalizedStringKey {
        switch self {
        case .stopped: "Stopped"
        case .starting: "Starting"
        case .ready: "Ready"
        case .recovering: "Restarting its engine"
        case .stopping: "Stopping"
        case .failed: "Failed"
        }
    }

    var color: Color {
        switch self {
        case .stopped: .secondary
        case .starting, .recovering, .stopping: .orange
        case .ready: .green
        case .failed: .red
        }
    }
}

struct ServerView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow
    @AppStorage("port") private var port = 8000
    @AppStorage("agentFolder") private var folderPath = ""
    @State private var choosingFolder = false
    @State private var problem: String?

    private var server: ServerController { app.server }
    private var folder: URL { folderPath.isEmpty ? .homeDirectory : URL(filePath: folderPath) }

    var body: some View {
        Form {
            if app.runtime == nil { Section { SplashMissing() } } else if app.splashUpdate != nil { Section { SplashUpdate() } }
            state
            if server.isRunning { activity }
            if case .secondary(let primary) = app.swarm.role {
                Section {
                    Label("This Mac takes no direct request, even from its own apps. Ask \(app.swarm.name(of: primary)).", systemImage: "lock.fill")
                    Button("Show the Swarm") { app.selection = .machines }
                }
            } else {
                agents
                ClientSettings(port: server.isRunning ? server.port : port)
                NetworkSection()
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Server")
        .navigationSubtitle(server.isRunning ? server.model ?? "" : "")
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { folderPath = url.path }
        }
    }

    private var state: some View {
        Section {
            LabeledContent("State") {
                HStack(spacing: 6) {
                    if case .starting(let progress) = server.state {
                        if let progress { ProgressView(value: progress).frame(width: 120) } else { ProgressView().controlSize(.small) }
                    }
                    Circle().fill(server.state.color).frame(width: 8, height: 8)
                    Text(server.state.title)
                }
            }
            if let draft = server.missingDraft {
                DraftOffer(repository: draft, port: port)
            } else if case .failed(let reason) = server.state {
                Text(verbatim: reason).foregroundStyle(.red).textSelection(.enabled)
            }
            if server.stoppedIdle, server.state == .stopped { Text("Stopped after a time without requests, as your settings ask.").foregroundStyle(.secondary) }
            if server.isRunning {
                LabeledContent("Model", value: server.model ?? "")
                LabeledContent("Engine", value: server.engine.title)
            } else {
                TextField("Port", value: $port, format: .number.grouping(.never))
                    .onChange(of: port) { port = min(max(port, 1024), 65_535) }
            }
            if let mistake = server.clientMistake { MistakeNote(mistake: mistake) }
            HStack {
                if server.isRunning {
                    Button("Stop", systemImage: "stop.fill") { Task { await server.stop() } }.disabled(server.state == .stopping)
                } else if app.startable.isEmpty {
                    Text("Download a model to start the server.").foregroundStyle(.secondary)
                } else {
                    if let last = app.lastModel {
                        Button("Start \(last.title)", systemImage: "play.fill") { app.start(last, port: port) }.lineLimit(1).truncationMode(.middle).help(Text(verbatim: last.title))
                    }
                    Menu("Start a Model") {
                        ForEach(app.startable, id: \.self) { model in
                            Button { app.start(model, port: port) } label: { Text(verbatim: model.title) }
                        }
                    }
                    .fixedSize()
                    .disabled(!app.canStart)
                }
                Spacer()
                if server.model != nil { Button("Show Log") { NSWorkspace.shared.open(server.log) } }
            }
        } footer: {
            if app.network.isOn {
                Text("This Mac and, with your key, the other computers of your private networks can reach the server. It stops when you quit Kanonotan.")
            } else {
                Text("Only this Mac and its Lima virtual machines can reach the server. It stops when you quit Kanonotan.")
            }
        }
    }

    private func speed(_ value: Double?) -> String {
        value.map { String(localized: "\($0.formatted(.number.precision(.fractionLength(0)))) tokens/s") } ?? "–"
    }

    private var activity: some View {
        Section("Activity") {
            LabeledContent {
                Text(verbatim: now).monospacedDigit()
                Button("Show Requests") { openWindow(id: RequestsView.window) }
            } label: { Text("Now") }
            LabeledContent("Memory used", value: server.status?.memoryBytes?.formatted(.byteCount(style: .memory)) ?? "–")
            if server.engine == .splash {
                LabeledContent("Left on the SSD", value: onDisk)
                    .help("Parts of the model that are read from the SSD when needed, which is slower. “Keep the whole model in memory”, on the model's page, avoids it where this Mac has the room.")
            }
            LabeledContent("Context", value: server.status?.contextTokens.map { String(localized: "\($0.formatted()) tokens") } ?? "–")
            LabeledContent("Reading speed", value: speed(server.status?.readingTokensPerSecond))
            LabeledContent("Writing speed", value: speed(server.status?.tokensPerSecond))
            if server.engine == .splash {
                LabeledContent("Speed-up model", value: server.status?.keptProposals.map { String(localized: "\($0.formatted(.percent.precision(.fractionLength(0)))) of its words kept") } ?? "–")
                    .help("A small model proposes the next words, and the large one checks them. The more are kept, the faster it writes.")
                LabeledContent("Neural Engine", value: neuralEngine)
                    .help(server.status?.neuralEngineReason ?? String(localized: "It helps the GPU read long prompts, with dense models only. The GPU does the rest."))
            }
            LabeledContent("Read from the cache", value: cacheUse)
                .help("What the model had already read, such as the agent's instructions, and did not read again. The larger the share, the sooner it answers.")
            LabeledContent("Requests", value: server.status.map { String(localized: "\($0.activeRequests) running, \($0.completedRequests) done") } ?? "–")
            LabeledContent("Tokens since the start") {
                Text("\(server.requests.totals.read.formatted()) read, \(server.requests.totals.written.formatted()) written").monospacedDigit()
            }
            if server.status?.isReleased == true {
                Label("Memory freed after a pause. The next request loads the model again.", systemImage: "moon.zzz").foregroundStyle(.secondary)
            }
            if let model = server.model {
                WaitRow(wait: app.wait(model, shape: server.local?.shape ?? app.cached(model)?.shape))
                ToolRow(score: app.facts[model]?.tools)
            }
            tests
        }
    }

    private var now: String {
        guard let pace = server.requests.paces.last, !server.requests.running.isEmpty else { return String(localized: "No request") }
        return pace.writing > 0 || pace.reading == 0 ? String(localized: "Writes \(pace.writing.formatted(.number.precision(.fractionLength(0)))) tokens/s")
            : String(localized: "Reads \(pace.reading.formatted(.number.precision(.fractionLength(0)))) tokens/s")
    }

    private var onDisk: String {
        // Freed after a pause, none of it is in memory.
        guard let status = server.status, !status.isReleased, let bytes = status.bytesOnDisk else { return "–" }
        return bytes == 0 ? String(localized: "Nothing: the whole model is in memory") : String(localized: "\(bytes.formatted(.byteCount(style: .memory))), read when needed")
    }

    private var cacheUse: String {
        guard let last = server.lastCacheUse else { return "–" }
        return String(localized: "\(last.share.formatted(.percent.precision(.fractionLength(0)))) of the last \(last.total.formatted()) tokens")
    }

    private var neuralEngine: String {
        switch server.status?.neuralEngine {
        case .helping: String(localized: "Helps to read prompts")
        case .waiting: String(localized: "Ready for long prompts")
        case .off: String(localized: "Not used")
        case .stopped: String(localized: "Stopped, the GPU took over")
        case nil: "–"
        }
    }

    private var canTest: Bool { server.state == .ready && !app.comparison.isRunning && server.testing == nil && server.status?.activeRequests ?? 0 == 0 }

    @ViewBuilder private var tests: some View {
        LabeledContent {
            if server.testing == .speed {
                ProgressView().controlSize(.small)
                Button("Cancel") { server.cancelTest() }
            } else {
                Button("Test the Speed") { server.testSpeed() }.disabled(!canTest)
            }
        } label: {
            Text("Speed test")
            Text("Reads about 2,800 tokens and writes 256 of code, in a minute at most on most models. Other texts are written more slowly.")
        }
        LabeledContent {
            if case .tools(let done) = server.testing {
                ProgressView(value: Double(done), total: Double(server.toolQuestions.count)).frame(width: 120)
                Button("Cancel") { server.cancelTest() }
            } else {
                EditToolsButton()
                Button("Test the Tools") { server.testTools() }.disabled(!canTest)
            }
        } label: {
            Text("Tool test")
            Text("Asks \(server.toolQuestions.count) questions that need a tool, such as reading a file. No tool is run.")
        }
        if let failure = server.testFailure { Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled) }
    }

    private var agents: some View {
        Section {
            LabeledContent("Project folder for the agent") {
                Text(verbatim: (folder.path as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.head)
                Button("Choose…") { choosingFolder = true }
            }
            ForEach(Agent.allCases) { agent in
                LabeledContent(agent.title) {
                    if let command = app.command(for: agent, port: server.isRunning ? server.port : port) {
                        CopyButton(title: "Copy Command", text: command)
                        Button("Open") { open(agent) }.disabled(server.state != .ready)
                    } else {
                        Text("Only with a model Splash runs").foregroundStyle(.secondary)
                    }
                }
            }
            if let problem { Label(problem, systemImage: "exclamationmark.triangle") }
        } header: {
            Text("Coding agents")
        } footer: {
            Text("Opens the agent in your terminal, connected to the running model. The agent must be installed.")
        }
    }

    private func open(_ agent: Agent) {
        do {
            if let script = try app.script(for: agent, in: folder) { problem = NSWorkspace.shared.open(script) ? nil : String(localized: "No app opens terminal scripts on this Mac.") }
        } catch { problem = AppModel.words(error) }
    }
}

/// What an app asks for in its settings to use the server.
private struct ClientSettings: View {
    let port: Int

    var body: some View {
        Section {
            row("Address", "Most apps ask for this one, often as “base URL” or “OpenAI compatible”.", "http://127.0.0.1:\(port)/v1")
            row("Address for the Anthropic API", "For apps made for Claude.", "http://127.0.0.1:\(port)")
            row("Address in a Lima virtual machine", "For an app that runs in a virtual machine of this Mac.", "http://\(ServeSettings.virtualMachineHost):\(port)/v1")
            row("Model name", "It stays the same whatever the model, so you can change models without changing their settings.", ServeSettings.clientName)
        } header: {
            Text("Other apps")
        } footer: {
            Text("No key is needed. If an app insists on one, any word will do.")
        }
    }

    private func row(_ title: LocalizedStringKey, _ note: LocalizedStringKey, _ value: String) -> some View {
        LabeledContent {
            Text(verbatim: value).monospaced().textSelection(.enabled)
            CopyButton(title: "Copy", text: value)
        } label: {
            Text(title)
            Text(note)
        }
    }
}

private struct MistakeNote: View {
    @Environment(AppModel.self) private var app
    let mistake: ClientMistake

    var body: some View {
        LabeledContent {
            Button("Dismiss") { app.server.forgetClientMistake() }
        } label: {
            Label {
                switch mistake {
                case .model:
                    Text("An app asked for a model by another name, and was refused.")
                    Text("In its settings, give the model name \(ServeSettings.clientName).")
                case .address(let path):
                    Text("An app used a wrong address, and was refused.")
                    Text("It asked for \(path). Copy the address from “Other apps” below into its settings.")
                }
            } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
        }
    }
}

/// Splash never starts a model without the small one that speeds it up.
private struct DraftOffer: View {
    @Environment(AppModel.self) private var app
    let repository: String
    let port: Int

    var body: some View {
        if let download = app.library.current, download.id == repository {
            DownloadProgress(download: download)
        } else {
            LabeledContent("This model needs its speed-up model, which is downloaded once.") {
                Button("Download and Start", systemImage: "arrow.down.circle") { app.downloadDraft(repository, port: port) }.disabled(app.library.waiting.contains(repository))
            }
            if let failure = app.library.failures[repository] {
                Label(AppModel.words(failure), systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
            }
        }
    }
}
