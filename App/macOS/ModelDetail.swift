import AppKit
import KanonotanKit
import SwiftUI

/// A model of the Hub, with what it takes to run each of its variants.
struct ModelDetail: View {
    /// A thing Splash can serve: a GGUF variant, or a whole MLX repository.
    struct Choice: Identifiable, Hashable {
        let id: String
        let title: String
        let size: Int64
        var hasMTP = false
        /// Splash knows its format.
        var isReadable = true
    }

    @Environment(AppModel.self) private var app
    @Environment(\.openURL) private var openURL
    let model: HubModel
    @State private var choices: [Choice] = []
    @State private var chosen: Choice.ID?
    @State private var shape: ModelShape?
    @State private var problem: String?
    @State private var needsTerms = false
    @State private var loading = true
    /// Another try cancels the one under way.
    @State private var tries = 0

    private var selected: Choice? { choices.first { $0.id == chosen } }

    var body: some View {
        Form {
            if needsTerms { terms }
            if let problem { Label(problem, systemImage: "exclamationmark.triangle") }
            if EngineSupport.loads(model, shape: shape) == false {
                Label("Splash does not load this model: its architecture or its size.", systemImage: "xmark.octagon")
            }
            if let selected { ModelActions(id: selected.id, size: selected.size, title: selected.title, isReadable: selected.isReadable) }
            Section("Will it run on this Mac?") {
                if loading { ProgressView().controlSize(.small) }
                ForEach(choices) { choice in
                    ChoiceRow(choice: choice, fit: app.fit(choice.id, size: choice.size, shape: shape), chosen: chosen == choice.id) { chosen = choice.id }
                }
                if !loading, choices.isEmpty, problem == nil { Text("No model files found.").foregroundStyle(.secondary) }
                if let selected, !selected.isReadable {
                    Text("Splash does not read the format of this variant. Choose another one.").font(.callout).foregroundStyle(.secondary)
                } else if let selected, EngineSupport.loads(model, shape: shape) != false { WaitRow(wait: app.wait(selected.id, shape: shape)) }
            }
            if let selected {
                ModelSettings(id: selected.id, maximumContext: shape?.maximumContext ?? model.contextLength, architecture: model.architecture)
            }
        }
        .formStyle(.grouped)
        .navigationTitle(model.name)
        .navigationSubtitle(model.owner)
        .toolbar { HubButton(id: model.id) }
        .task(id: [app.hasToken ? 1 : 0, tries]) { await load() }
    }

    private var terms: some View {
        Section {
            Label("This model asks you to accept its terms on Hugging Face.", systemImage: "lock")
            if !app.hasToken { Text("Then add your token in Settings.").foregroundStyle(.secondary) }
            HStack {
                if let page = HubClient.page(model.id) { Button("Open Its Page") { openURL(page) } }
                if !app.hasToken { SettingsLink { Text("Add a Token…") } }
                Button("Check Again") { tries += 1 }
            }
        }
    }

    private func load() async {
        (loading, problem, needsTerms) = (true, nil, false)
        defer { if !Task.isCancelled { loading = false } }
        if model.gate != .open {
            do { try await app.hub.checkAccess(model.id) } catch HubError.gated, HubError.unauthorized { needsTerms = true } catch { if !Task.isCancelled { problem = AppModel.words(error) } }
            guard !Task.isCancelled else { return }
        }
        do {
            let files = try await app.hub.files(model.id)
            let variants = model.format == .gguf ? HubDecoding.variants(files) : []
            // Of the few whose name leaves a doubt; without an answer, the name alone counts.
            var rotated: Set<String> = []
            for variant in variants where EngineSupport.mayBeRotated(variant: variant.name) {
                if let file = variant.files.first, (try? await app.hub.isRotated(file, of: model.id)) == true { rotated.insert(variant.name) }
            }
            guard !Task.isCancelled else { return }
            choices = model.format == .gguf
                ? variants.map {
                    Choice(id: ([model.id] + [$0.selector].compactMap(\.self)).joined(separator: ":"), title: $0.name, size: $0.size, hasMTP: $0.hasMTP,
                           isReadable: EngineSupport.reads(variant: $0.name, isRotated: rotated.contains($0.name)))
                }
                : [Choice(id: model.id, title: "MLX", size: HubDecoding.weightBytes(files))].filter { $0.size > 0 }
            let found = try? await app.hub.shape(of: model)
            guard !Task.isCancelled else { return }
            shape = found
            // The largest that is comfortable: more bits, better answers.
            if chosen == nil { chosen = (choices.last { $0.isReadable && !$0.hasMTP && app.fit($0.id, size: $0.size, shape: shape).verdict == .comfortable } ?? choices.first(where: \.isReadable) ?? choices.first)?.id }
        } catch HubError.gated, HubError.unauthorized {
            needsTerms = true
        } catch {
            if !Task.isCancelled { problem = AppModel.words(error) }
        }
    }
}

/// A model on this Mac. Works without the Hub, which only completes what the files do not tell.
struct InstalledDetail: View {
    @Environment(AppModel.self) private var app
    let model: InstalledModel
    @State private var shape: ModelShape?

    private var local: LocalModel? { app.cached(model.id) }
    private var known: ModelShape? { local?.shape ?? shape }

    var body: some View {
        Form {
            if !model.isComplete { Label("Some files of this model are missing. Download it again.", systemImage: "exclamationmark.triangle") }
            Section {
                LabeledContent("Size", value: model.size.formatted(.byteCount(style: .file)))
                // Always there, so that the buttons below never move under the pointer.
                LabeledContent("On this Mac") { VerdictLabel(fit: app.fit(model.id, size: model.size, shape: known)) }
                WaitRow(wait: app.wait(model.id, shape: known))
                ToolRow(score: app.facts[model.id]?.tools)
            }
            ModelActions(id: model.id, size: model.size)
            if let local { Migration(model: local) }
            ModelSettings(id: model.id, maximumContext: known?.maximumContext, architecture: local?.architecture)
        }
        .formStyle(.grouped)
        .navigationTitle(model.repository.split(separator: "/").last.map(String.init) ?? model.id)
        .navigationSubtitle(model.variant ?? "MLX")
        .toolbar { HubButton(id: model.repository) }
        .task {
            guard let found = try? await app.hub.model(model.repository) else { return }
            shape = try? await app.hub.shape(of: found)
        }
    }
}

private struct HubButton: View {
    @Environment(\.openURL) private var openURL
    let id: String

    var body: some View {
        if let page = HubClient.page(id) { Button("Open on Hugging Face", systemImage: "safari") { openURL(page) } }
    }
}

/// Download, start or delete, by what the model is at now.
struct ModelActions: View {
    @Environment(AppModel.self) private var app
    @AppStorage("port") private var port = 8000
    let id: String
    let size: Int64
    var title: String?
    var isReadable = true
    @State private var deleting = false

    private var installed: InstalledModel? { app.library.installed.first { $0.id == id } }
    private var served: Bool { app.server.isRunning && app.server.local == nil && app.server.model == id }

    var body: some View {
        Section {
            if app.runtime == nil {
                SplashMissing()
            } else if let download = app.library.current, download.id == id {
                DownloadProgress(download: download)
                Button("Cancel Download") { app.library.cancel(id) }
            } else if app.library.waiting.contains(id) {
                HStack {
                    Text("Waiting for the download before it.").foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel Download") { app.library.cancel(id) }
                }
            } else if app.library.removing.contains(id) {
                HStack { ProgressView().controlSize(.small); Text("Deleting…") }
            } else if let installed {
                HStack {
                    if served {
                        Button("Show Server") { app.selection = .server }
                    } else if installed.isComplete {
                        Button("Start", systemImage: "play.fill") { app.start(id, port: port) }
                            .buttonStyle(.borderedProminent)
                            .disabled(!app.canStart || app.isLeaving(.installed(id)))
                        if app.server.isRunning { Text("Stop the running model first.").foregroundStyle(.secondary) }
                    } else {
                        Button("Download Again", systemImage: "arrow.down.circle") { app.download(id) }
                    }
                    Spacer()
                    Button("Delete…", role: .destructive) { deleting = true }
                        .disabled(served || app.comparison.isRunning || app.isLeaving(.installed(id)) || app.library.isFetching(id))
                }
            } else {
                Button("Download \(size.formatted(.byteCount(style: .file)))", systemImage: "arrow.down.circle") { app.download(id) }
                    .buttonStyle(.borderedProminent).disabled(!isReadable)
            }
            if let failure = app.library.failures[id], app.library.current?.id != id {
                Label(AppModel.words(failure), systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
            }
        } header: {
            if let title { Text(verbatim: title) }
        } footer: {
            if app.runtime != nil, installed == nil { Text("Splash adds the files for images and a small speed-up model, often 2 to 5 GB more.") }
        }
        .confirmationDialog("Delete \(id)?", isPresented: $deleting) {
            Button("Delete", role: .destructive) { Task { await app.library.remove(id) } }
        } message: {
            Text("Its files leave the Hugging Face cache, which other apps share. Files another Splash model uses stay. This cannot be undone.")
        }
    }
}

struct SplashMissing: View {
    @Environment(AppModel.self) private var app
    @State private var problem: String?

    var body: some View {
        // Looked for again with each check, which the app also makes when it comes to the front.
        let homebrew = SplashRuntime.homebrew()
        VStack(alignment: .leading, spacing: 6) {
            Label("Splash, which runs the models, is not installed.", systemImage: "shippingbox")
            if homebrew == nil {
                Text("It is installed with Homebrew, which this Mac does not have either. Install Homebrew first, then run this command.").foregroundStyle(.secondary)
            } else {
                Text("Kanonotan can open your terminal and install it with this command.").foregroundStyle(.secondary)
            }
            Text(verbatim: SplashRuntime.installCommand).font(.callout.monospaced()).textSelection(.enabled)
        }
        HStack {
            if let homebrew {
                Button("Install in Terminal") { install(homebrew) }.buttonStyle(.borderedProminent)
            } else if let site = URL(string: "https://brew.sh") {
                Link("Get Homebrew", destination: site)
            }
            CopyButton(title: "Copy Command", text: SplashRuntime.installCommand)
            Button("Check Again") { Task { await app.refresh() } }
        }
        if let problem { Label(problem, systemImage: "exclamationmark.triangle") }
    }

    private func install(_ homebrew: URL) {
        do { problem = NSWorkspace.shared.open(try app.installer(homebrew)) ? nil : String(localized: "No app opens terminal scripts on this Mac.") } catch { problem = AppModel.words(error) }
    }
}

struct CopyButton: View {
    let title: LocalizedStringKey
    let text: String

    var body: some View {
        Button(title) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }
}

struct ModelSettings: View {
    @Environment(AppModel.self) private var app
    let id: String
    let maximumContext: Int?
    let architecture: String?

    var body: some View {
        if app.server.isRunning, app.server.model == id {
            Label("Changes apply at the next start.", systemImage: "info.circle").foregroundStyle(.secondary)
        }
        if let problem = app.settingsProblem { Label(problem, systemImage: "exclamationmark.triangle") }
        SettingsForm(settings: app.settings(for: id), maximumContext: maximumContext, reasoning: app.reasoning(id, architecture: architecture))
    }
}

private struct ChoiceRow: View {
    @Environment(AppModel.self) private var app
    let choice: ModelDetail.Choice
    let fit: MemoryFit
    let chosen: Bool
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            HStack {
                Image(systemName: chosen ? "largecircle.fill.circle" : "circle").foregroundStyle(chosen ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                Text(verbatim: choice.title).monospaced()
                if choice.hasMTP { Text("MTP part not used").font(.caption).foregroundStyle(.secondary).help("Splash does not use this part, which only makes the file larger. It speeds up writing with a small model of its own.") }
                if app.library.installed.contains(where: { $0.id == choice.id }) { Text("On this Mac").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Text(choice.size.formatted(.byteCount(style: .file))).foregroundStyle(.secondary)
                Group {
                    if choice.isReadable { VerdictLabel(fit: fit) } else { UnreadableLabel() }
                }
                .frame(width: 130, alignment: .leading)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// In place of the verdict: memory does not matter then.
struct UnreadableLabel: View {
    var body: some View {
        Label("Not supported", systemImage: "nosign").foregroundStyle(.secondary).help("Splash does not read this format.")
    }
}

struct VerdictLabel: View {
    let fit: MemoryFit

    var body: some View {
        verdict.help(help)
    }

    private var help: String {
        let need = fit.required.formatted(.byteCount(style: .memory)), limit = fit.limit.formatted(.byteCount(style: .memory))
        return String(localized: "Needs about \(need) of the \(limit) a model may use.")
    }

    @ViewBuilder private var verdict: some View {
        switch fit.verdict {
        case .comfortable: Label("Runs well", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .tight: Label("Tight", systemImage: "exclamationmark.circle.fill").foregroundStyle(.orange)
        case .tooLarge: Label("Too large", systemImage: "xmark.circle.fill").foregroundStyle(.red)
        case .unknown: Label("Unknown", systemImage: "questionmark.circle").foregroundStyle(.secondary)
        }
    }
}

/// Memory says whether a model runs, this whether one wants to work with it.
struct WaitRow: View {
    let wait: AgentWait?

    var body: some View {
        // Always there, as the verdict is.
        LabeledContent("With coding agents") {
            if let wait {
                Label(title(wait.level), systemImage: wait.level == .slow ? "tortoise.fill" : wait.level == .fair ? "gauge.with.dots.needle.50percent" : "hare.fill")
                    .foregroundStyle(wait.level == .slow ? .orange : wait.level == .fair ? .yellow : .green)
                    .help(help(wait))
            } else {
                Label("Unknown", systemImage: "questionmark.circle").foregroundStyle(.secondary)
            }
        }
        if let wait {
            Text(wait.isMeasured ? "Claude Code waits about \(duration(wait, AgentWait.claudeCode)) for its first answer, as measured on this Mac. The next ones start at once."
                                 : "Claude Code would wait about \(duration(wait, AgentWait.claudeCode)) for its first answer: a rough estimate until the model has run. The next ones start at once.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func title(_ level: AgentWait.Level) -> LocalizedStringKey {
        switch level {
        case .fast: "Fast"
        case .fair: "Fair"
        case .slow: "Slow"
        }
    }

    private func help(_ wait: AgentWait) -> String {
        String(localized: "Reads \(wait.tokensPerSecond.formatted(.number.precision(.significantDigits(2)))) tokens/s. OpenCode and Hermes send less: about \(duration(wait, AgentWait.others)).")
    }

    private func duration(_ wait: AgentWait, _ tokens: Int) -> String {
        let seconds = wait.seconds(for: tokens)
        // Rounded as roughly as it is known.
        let rounded = seconds < 60 ? max((seconds / 5).rounded() * 5, 5) : (seconds / 60).rounded() * 60
        return Duration.seconds(rounded).formatted(.units(allowed: [.minutes, .seconds], width: .abbreviated))
    }
}

/// Whether the model looks before it answers. Shown only once it was tested.
struct ToolLabel: View {
    let score: ToolScore

    var body: some View {
        Label("\(score.right) of \(score.total) right", systemImage: score.isReliable ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
            .foregroundStyle(score.isReliable ? .green : .orange)
    }
}

struct ToolRow: View {
    let score: ToolScore?

    var body: some View {
        if let score {
            LabeledContent("Tool calls") {
                ToolLabel(score: score)
            }
            if score.withoutTool > 0 {
                Text("Answers without a tool: \(score.withoutTool). It may then make up what is in a file.").font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}
