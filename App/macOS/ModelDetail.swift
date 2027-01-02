import AppKit
import KanonotanKit
import SwiftUI

/// A model of the Hub, with what it takes to run each of its variants.
struct ModelDetail: View {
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
    private var obstacle: EngineSupport.Obstacle? { EngineSupport.obstacle(model, shape: shape) }
    /// Splash refuses the whole model, which llama.cpp may run.
    private var goesToLlama: Bool { obstacle.map { model.format == .gguf && $0.mayRunWithLlama } ?? false }
    private func fit(_ choice: Choice) -> MemoryFit { app.fit(app.held(choice, of: model.id)?.name ?? choice.id, size: choice.size, shape: shape, engine: goesToLlama ? .llama : nil) }

    var body: some View {
        Form {
            Section { HubLink(id: model.id) }
            if needsTerms { terms }
            if let problem { Label(problem, systemImage: "exclamationmark.triangle") }
            if let obstacle { ObstacleSection(obstacle: obstacle, goesToLlama: goesToLlama) }
            if let selected, goesToLlama { LlamaActions(choice: selected, repository: model.id, architecture: model.architecture, needsTerms: needsTerms) } else if let selected { ModelActions(id: selected.id, size: selected.size, title: selected.title, isReadable: selected.isReadable, runs: obstacle == nil) }
            if let selected, selected.isReadable, obstacle == nil { SwarmDownload(model: SwarmModel(id: selected.id, size: selected.size, shape: shape)) }
            Section("Will it run on this Mac?") {
                if loading { ProgressView().controlSize(.small) }
                ForEach(choices) { choice in
                    ChoiceRow(choice: choice, fit: fit(choice), general: obstacle, llama: goesToLlama, isHeld: app.held(choice, of: model.id) != nil, chosen: chosen == choice.id) { chosen = choice.id }
                }
                if !loading, choices.isEmpty, problem == nil { Text("No model files found.").foregroundStyle(.secondary) }
                if let selected, goesToLlama {
                    let fit = fit(selected)
                    FitReason(fit: fit)
                    if let held = app.held(selected, of: model.id) { RoomRow(model: .local(held), required: fit.required) }
                } else if let selected, selected.isReadable, obstacle == nil {
                    let fit = fit(selected)
                    FitReason(fit: fit)
                    RoomRow(model: .installed(selected.id), required: fit.required)
                    WaitRow(wait: app.wait(selected.id, shape: shape))
                }
            }
            if let selected, goesToLlama {
                // Its name here can be another one, and it has its own page.
                if let held = app.held(selected, of: model.id), let engine = app.engine(for: .local(held)) {
                    ModelSettings(id: held.name, maximumContext: held.shape?.maximumContext, architecture: held.architecture, engine: engine, engines: app.engines(for: .local(held)))
                }
            } else if let selected {
                ModelSettings(id: selected.id, maximumContext: shape?.maximumContext ?? model.contextLength, architecture: model.architecture)
            }
        }
        .formStyle(.grouped)
        .navigationTitle(model.name)
        .navigationSubtitle(model.owner)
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
            let all = try await app.choices(of: model)
            guard !Task.isCancelled else { return }
            choices = all
            let found = try? await app.hub.shape(of: model)
            guard !Task.isCancelled else { return }
            shape = found
            if chosen == nil, goesToLlama { chosen = (choices.first { app.held($0, of: model.id) != nil } ?? app.bestForLlama(of: choices, shape: shape))?.id }
            if chosen == nil { chosen = (app.best(of: choices, shape: shape) ?? choices.first(where: \.isReadable) ?? choices.first)?.id }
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
                HubLink(id: model.repository)
                LabeledContent("Size", value: model.size.formatted(.byteCount(style: .file)))
                // Always there, so that the buttons below never move under the pointer.
                let fit = app.fit(model.id, size: model.size, shape: known)
                LabeledContent("On this Mac") { VerdictLabel(fit: fit) }
                RoomRow(model: .installed(model.id), required: fit.required)
                WaitRow(wait: app.wait(model.id, shape: known))
                ToolRow(score: app.facts[model.id]?.tools)
            }
            ModelActions(id: model.id, size: model.size)
            SwarmDownload(model: SwarmModel(id: model.id, size: model.size, shape: known))
            if let local { Migration(model: local) }
            ModelSettings(id: model.id, maximumContext: known?.maximumContext, architecture: local?.architecture, engine: app.engine(for: .installed(model.id)) ?? .splash, engines: app.engines(for: .installed(model.id)))
        }
        .formStyle(.grouped)
        .navigationTitle(model.repository.split(separator: "/").last.map(String.init) ?? model.id)
        .navigationSubtitle(model.variant ?? "MLX")
        .task {
            guard let found = try? await app.hub.model(model.repository) else { return }
            shape = try? await app.hub.shape(of: found)
        }
    }
}

/// The page of a model, in the browser.
struct HubLink: View {
    let id: String
    /// For a row.
    var isShort = false

    var body: some View {
        if let page = HubClient.page(id) {
            let link = Link(destination: page) { Label(isShort ? "Its Page" : "View on Hugging Face", systemImage: "arrow.up.right.square") }.help(Text(verbatim: page.absoluteString))
            if isShort { link } else { LabeledContent { link } label: { Text(verbatim: id).textSelection(.enabled) } }
        }
    }
}

/// Where a model is: green on this Mac, blue still to download.
struct PresenceLabel: View {
    let isHere: Bool
    var text: LocalizedStringKey?

    var body: some View {
        // No Label: a sidebar gives its icons the color of the app.
        HStack(spacing: 4) {
            Image(systemName: isHere ? "checkmark.circle.fill" : "icloud.and.arrow.down").accessibilityHidden(true)
            Text(text ?? (isHere ? "Downloaded" : "To download"))
        }
        .foregroundStyle(isHere ? .green : .blue)
    }
}

/// Deletes the files of a model, once the user confirms.
struct DeleteButton: View {
    @Environment(AppModel.self) private var app
    let model: AppModel.Startable
    let size: Int64
    /// For a row: the icon alone.
    var isSmall = false
    @State private var deleting = false

    private var isAway: Bool { if case .local(let model) = model { app.local.isAway(model) || app.local.copy?.model.id == model.id } else { app.library.isFetching(model.name) } }

    var body: some View {
        Group {
            if isSmall {
                Button("Delete the Files…", systemImage: "trash") { deleting = true }.labelStyle(.iconOnly).buttonStyle(.borderless)
            } else {
                Button("Delete the Files…", systemImage: "trash", role: .destructive) { deleting = true }.foregroundStyle(.red)
            }
        }
        .help(app.isServing(model) ? "Stop this model before you delete it." : "Deletes this model's files from this Mac.")
        .disabled(app.isBusy(model) || isAway)
        .confirmationDialog("Delete \(model.name)?", isPresented: $deleting) {
            Button("Delete \(size.formatted(.byteCount(style: .file)))", role: .destructive) { Task { await delete() } }
        } message: { message }
    }

    private func delete() async {
        switch model {
        case .installed(let id): await app.delete(id)
        case .local(let model): await app.delete(model)
        }
    }

    private var message: Text {
        switch model {
        case .installed: Text("Its files leave the Hugging Face cache, which other apps share. Files another Splash model uses stay. This cannot be undone.")
        case .local(let model) where model.isSpeedUp == true: Text("It speeds up other models, which download it again when they need it. This cannot be undone.")
        case .local(let model) where model.place.kind == .splash: Text("Another app may have downloaded it, and would have to do it again. This cannot be undone.")
        case .local(let model): Text("Its files go to the Trash, and \(model.place.title) no longer finds it.")
        }
    }
}

extension EngineSupport.Obstacle {
    /// Splash does not know the model, which says nothing of its files.
    var mayRunWithLlama: Bool { switch self { case .architecture, .size: true; default: false } }

    /// A few words, for a row.
    var brief: String {
        switch self {
        case .files: String(localized: "Neither GGUF nor MLX")
        case .architecture(let name): LlamaRecipe.of(name) == nil ? String(localized: "Unknown architecture: \(name)") : String(localized: "Needs its own llama.cpp")
        case .size: String(localized: "Size not accepted")
        case .format, .rotated, .weights, .layout: String(localized: "Format not read")
        case .speedUp: String(localized: "Speed-up model")
        }
    }

    var reason: String {
        switch self {
        case .files: String(localized: "Its files are neither GGUF nor MLX, the two kinds Splash reads. Look for a GGUF or MLX version of it.")
        case .architecture(let name) where LlamaRecipe.of(name) != nil: String(localized: "Splash does not know its architecture, “\(name)”.")
        case .architecture(let name): String(localized: "Splash does not know its architecture, “\(name)”. It runs these: \(EngineSupport.architectures.formatted()). No setting changes this: choose another model.")
        case .size(let name, let width, let known):
            String(localized: "Splash knows its architecture, “\(name)”, but not in this size: this model has a width of \(String(width)), and Splash takes only \(known.map { String($0) }.formatted(.list(type: .or))). Look for another size of the same family.")
        case .format(let name): String(localized: "Splash does not read the “\(name)” format. Another variant of the same model may work.")
        case .rotated: String(localized: "The weights of this variant are rotated, and Splash reads those only in the PQ2_0 format. Choose a PQ2_0 variant.")
        case .weights: String(localized: "Its file holds weights of a type Splash does not read. Another variant of the same model may work.")
        case .layout: String(localized: "Its MLX files are arranged for another program, which its page names, and Splash does not read them. Look for a GGUF version, or an MLX one for all apps.")
        case .speedUp: String(localized: "It does not run alone: Splash uses it to make other models write faster.")
        }
    }
}

/// Says why a model does not run, and where to find one that does.
struct ObstacleSection: View {
    @Environment(AppModel.self) private var app
    let obstacle: EngineSupport.Obstacle
    /// Whether its page downloads it for llama.cpp.
    var goesToLlama = false
    private var recipe: LlamaRecipe? { if case .architecture(let name) = obstacle { LlamaRecipe.of(name) } else { nil } }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                if obstacle == .speedUp { Label("Speed-up model", systemImage: "hare") } else { Label("This model does not run with Splash", systemImage: "xmark.octagon.fill").foregroundStyle(.orange) }
                Text(obstacle.reason).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if goesToLlama, let recipe {
                Text("\(recipe.title) runs with its own version of llama.cpp, which Kanonotan can build on this Mac.").font(.callout).foregroundStyle(.secondary)
            } else if goesToLlama { Text("llama.cpp may run it: only its first start tells.").font(.callout).foregroundStyle(.secondary) }
            if obstacle != .speedUp, !goesToLlama { Button("See Models That Run") { (app.query, app.selection) = ("", .suggestions) } }
        }
    }
}

/// The figures, where memory is what stands in the way.
struct FitReason: View {
    let fit: MemoryFit

    var body: some View {
        if fit.verdict == .tooLarge || fit.verdict == .tight { Text(VerdictLabel(fit: fit).help).font(.callout).foregroundStyle(.secondary) }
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
    /// What Kanonotan knows of Splash may be older than Splash itself: a download stays possible, and Splash checks the model first.
    var runs = true

    private var installed: InstalledModel? { app.library.installed.first { $0.id == id } }
    private var served: Bool { app.server.isRunning && app.server.local == nil && app.server.model == id }

    var body: some View {
        Section {
            if let installed, installed.isComplete {
                PresenceLabel(isHere: true, text: "Downloaded on this Mac: \(installed.size.formatted(.byteCount(style: .file)))")
            } else if installed == nil {
                PresenceLabel(isHere: false, text: "On Hugging Face only, not downloaded")
            }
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
                    DeleteButton(model: .installed(id), size: installed.size)
                }
            } else {
                let button = Button("Download \(size.formatted(.byteCount(style: .file)))", systemImage: "arrow.down.circle") { app.download(id) }.disabled(!isReadable)
                if runs { button.buttonStyle(.borderedProminent).tint(.blue) } else { button }
            }
            if let failure = app.library.failures[id], app.library.current?.id != id {
                Label(AppModel.words(failure), systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
            }
        } header: {
            if let title { Text(verbatim: title) }
        } footer: {
            if app.runtime != nil, installed == nil { Text("Splash adds the files for images and a small speed-up model, often 2 to 5 GB more.") }
        }
    }
}

/// Download, start or delete a GGUF model that Splash refuses and llama.cpp may run.
struct LlamaActions: View {
    @Environment(AppModel.self) private var app
    @AppStorage("port") private var port = 8000
    let choice: Choice
    let repository: String
    let architecture: String?
    let needsTerms: Bool

    private var id: String { choice.id }
    private var held: LocalModel? { app.held(choice, of: repository) }
    private var recipe: LlamaRecipe? { LlamaRecipe.of(architecture) }
    private var isReady: Bool { recipe.map { app.recipes[$0.id] != nil } ?? (app.llama != nil) }

    var body: some View {
        Section {
            if let held { PresenceLabel(isHere: true, text: "Downloaded on this Mac: \(held.size.formatted(.byteCount(style: .file)))") } else { PresenceLabel(isHere: false, text: "On Hugging Face only, not downloaded") }
            if let download = app.library.current, download.id == id {
                DownloadProgress(download: download)
                Button("Cancel Download") { app.library.cancel(id) }
            } else if app.library.waiting.contains(id) {
                HStack {
                    Text("Waiting for the download before it.").foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel Download") { app.library.cancel(id) }
                }
            } else if app.library.removing.contains(repository) {
                HStack { ProgressView().controlSize(.small); Text("Deleting…") }
            } else if let held {
                HStack {
                    if app.isServing(.local(held)) {
                        Button("Show Server") { app.selection = .server }
                    } else if isReady {
                        Button("Start", systemImage: "play.fill") { app.start(held, port: port) }
                            .buttonStyle(.borderedProminent).disabled(!app.canStart || app.isLeaving(.local(held)))
                        if app.server.isRunning { Text("Stop the running model first.").foregroundStyle(.secondary) }
                    }
                    Spacer()
                    DeleteButton(model: .local(held), size: held.size)
                }
            } else {
                Button("Download \(choice.size.formatted(.byteCount(style: .file)))", systemImage: "arrow.down.circle") { app.fetch(id) }
                    .buttonStyle(.borderedProminent).tint(.blue).disabled(needsTerms)
            }
            if let partial = app.library.partials[repository], !app.library.isFetching(repository) {
                LabeledContent("Download not finished") {
                    Text(partial.formatted(.byteCount(style: .file)))
                    Button("Delete") { app.library.removePartial(of: repository) }
                }
                .help("The next download goes on from there.")
            }
            if let failure = app.library.failures[id] ?? app.library.failures[repository], app.library.current?.id != id {
                Label(AppModel.words(failure), systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
            }
        } header: {
            Text(verbatim: choice.title)
        } footer: {
            if held == nil { Text("Kanonotan downloads it itself, to the Hugging Face cache, with the file for images where there is one.") }
        }
        .task(id: repository) { app.library.findPartial(of: repository) }
        if !isReady { Section { if let recipe { RecipeMissing(recipe: recipe) } else { LlamaMissing() } } }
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
    var engine = Engine.splash
    /// Those that can run it on this Mac.
    var engines: [Engine] = []

    var body: some View {
        if app.server.isRunning, app.server.model == id {
            Label("Changes apply at the next start.", systemImage: "info.circle").foregroundStyle(.secondary)
        }
        if let problem = app.settingsProblem { Label(problem, systemImage: "exclamationmark.triangle") }
        ProfileSection(id: id)
        if engines.count > 1 {
            Section {
                Picker(selection: app.settings(for: id).engine) {
                    Text("Automatic (\(engines[0].title))").tag(Engine?.none)
                    ForEach(engines, id: \.self) { Text(verbatim: $0.title).tag(Engine?.some($0)) }
                } label: {
                    Text("Engine")
                    Text("Splash is made for this kind of Mac. llama.cpp knows more models.")
                }
            }
        }
        SettingsForm(settings: app.settings(for: id), maximumContext: maximumContext, reasoning: app.reasoning(id, architecture: architecture), engine: engine, recipe: engine == .llama ? LlamaRecipe.of(architecture) : nil)
    }
}

private struct ChoiceRow: View {
    @Environment(AppModel.self) private var app
    let choice: Choice
    let fit: MemoryFit
    /// What stands in the way of the whole model, which the page explains above.
    let general: EngineSupport.Obstacle?
    let llama: Bool
    let isHeld: Bool
    let chosen: Bool
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Image(systemName: chosen ? "largecircle.fill.circle" : "circle").foregroundStyle(chosen ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    Text(verbatim: choice.title).monospaced()
                    if choice.hasMTP { Text("MTP part not used").font(.caption).foregroundStyle(.secondary).help("Splash does not use this part, which only makes the file larger. It speeds up writing with a small model of its own.") }
                    let isHere = isHeld || app.library.installed.contains { $0.id == choice.id }
                    if isHere || llama || general == nil && choice.isReadable { PresenceLabel(isHere: isHere).font(.caption) }
                    Spacer()
                    Text(choice.size.formatted(.byteCount(style: .file))).foregroundStyle(.secondary)
                    Group {
                        if !llama, let obstacle = general ?? choice.obstacle { ObstacleLabel(obstacle: obstacle) } else { VerdictLabel(fit: fit) }
                    }
                    .frame(width: 130, alignment: .leading)
                }
                if general == nil, let obstacle = choice.obstacle { Text(obstacle.reason).font(.caption).foregroundStyle(.secondary).padding(.leading, 24) }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// In place of the verdict: memory does not matter then.
struct ObstacleLabel: View {
    let obstacle: EngineSupport.Obstacle

    var body: some View {
        Label(obstacle.brief, systemImage: "nosign").foregroundStyle(.secondary).help(obstacle.reason)
    }
}

struct VerdictLabel: View {
    let fit: MemoryFit

    var body: some View {
        verdict.help(help)
    }

    var help: String {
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
            WaitLabel(wait: wait)
        }
        if let wait {
            Text(wait.isMeasured ? "Claude Code waits about \(WaitLabel.duration(wait, AgentWait.claudeCode)) for its first answer, as measured on this Mac. The next ones start at once."
                                 : "Claude Code would wait about \(WaitLabel.duration(wait, AgentWait.claudeCode)) for its first answer: a rough estimate until the model has run. The next ones start at once.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }
}

struct WaitLabel: View {
    let wait: AgentWait?

    var body: some View {
        if let wait {
            Label(title(wait.level), systemImage: wait.level == .slow ? "tortoise.fill" : wait.level == .fair ? "gauge.with.dots.needle.50percent" : "hare.fill")
                .foregroundStyle(wait.level == .slow ? .orange : wait.level == .fair ? .yellow : .green)
                .help(help(wait))
        } else {
            Label("Unknown", systemImage: "questionmark.circle").foregroundStyle(.secondary)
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
        String(localized: "Reads \(wait.tokensPerSecond.formatted(.number.precision(.significantDigits(2)))) tokens/s. OpenCode and Hermes send less: about \(Self.duration(wait, AgentWait.others)).")
    }

    static func duration(_ wait: AgentWait, _ tokens: Int) -> String {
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
        Label(score.isCustom == true ? "\(score.right) of \(score.total) right, your questions" : "\(score.right) of \(score.total) right", systemImage: score.isReliable ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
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
            if let missed = score.missed {
                DisclosureGroup("Missed questions") { ForEach(Array(missed.enumerated()), id: \.offset) { Text(verbatim: $0.element).foregroundStyle(.secondary).textSelection(.enabled) } }
            }
        }
    }
}
