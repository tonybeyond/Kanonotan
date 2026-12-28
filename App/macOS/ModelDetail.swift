import AppKit
import KanonotanKit
import SwiftUI

struct ModelDetail: View {
    /// A thing Splash can serve: a GGUF variant, or a whole MLX repository.
    struct Choice: Identifiable, Hashable {
        let id: String
        let title: String
        let size: Int64
    }

    static let defaultContext = 65_536

    @Environment(AppModel.self) private var app
    @Environment(\.openURL) private var openURL
    let model: HubModel
    @State private var choices: [Choice] = []
    @State private var chosen: Choice.ID?
    @State private var shape: ModelShape?
    @State private var settings = ServeSettings()
    /// The choice `settings` belong to: nothing is saved before they are read.
    @State private var settingsOwner: Choice.ID?
    @State private var problem: String?
    @State private var needsTerms = false
    @State private var loading = true

    var body: some View {
        Form {
            if needsTerms { terms }
            if let problem { Label(problem, systemImage: "exclamationmark.triangle") }
            if EngineSupport.loads(model) == false {
                Label("Splash does not load this architecture.", systemImage: "xmark.octagon")
            }
            Section("Will it run on this Mac?") {
                if loading { ProgressView().controlSize(.small) }
                ForEach(choices) { choice in
                    ChoiceRow(choice: choice, fit: fit(choice), chosen: chosen == choice.id) { chosen = choice.id }
                }
                if !loading, choices.isEmpty, problem == nil { Text("No model files found.").foregroundStyle(.secondary) }
            }
            if let choice = choices.first(where: { $0.id == chosen }), settingsOwner == choice.id {
                SettingsForm(settings: $settings, maximumContext: shape?.maximumContext ?? model.contextLength)
                Section("Start with Splash") {
                    let command = (["splash"] + settings.arguments(model: choice.id, port: 8000)).map(Self.quoted).joined(separator: " ")
                    Text(command).font(.callout.monospaced()).textSelection(.enabled)
                    Button("Copy Command") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(command, forType: .string)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(model.name)
        .navigationSubtitle(model.owner)
        .toolbar {
            if let page = HubClient.page(model.id) {
                Button("Open on Hugging Face", systemImage: "safari") { openURL(page) }
            }
        }
        .task(id: app.hasToken) { await load() }
        .task(id: chosen) {
            guard let chosen else { return }
            settings = await app.store.settings(for: chosen)
            settingsOwner = chosen
        }
        .onChange(of: settings) {
            guard let owner = settingsOwner, owner == chosen else { return }
            let kept = settings
            Task { do { try await app.store.save(kept, for: owner) } catch { problem = AppModel.words(error) } }
        }
    }

    private var terms: some View {
        Section {
            Label("This model asks you to accept its terms on Hugging Face.", systemImage: "lock")
            if !app.hasToken { Text("Then add your token in Settings.").foregroundStyle(.secondary) }
            HStack {
                if let page = HubClient.page(model.id) { Button("Open Its Page") { openURL(page) } }
                if !app.hasToken { SettingsLink { Text("Add a Token…") } }
                Button("Check Again") { Task { await load() } }
            }
        }
    }

    private func fit(_ choice: Choice) -> MemoryFit {
        let settings = settingsOwner == choice.id ? settings : ServeSettings()
        let limit = settings.memoryLimitGB.map { min(app.mac.gpuLimit, Int64(clamping: $0) << 30) } ?? app.mac.gpuLimit
        return .evaluate(weights: choice.size, shape: shape, context: settings.context ?? Self.defaultContext,
                         precision: settings.cachePrecision.flatMap(CachePrecision.init) ?? .int8, limit: limit)
    }

    private func load() async {
        (loading, problem, needsTerms) = (true, nil, false)
        defer { loading = false }
        if model.gate != .open {
            do { try await app.hub.checkAccess(model.id) } catch HubError.gated, HubError.unauthorized { needsTerms = true } catch { problem = AppModel.words(error) }
        }
        do {
            let files = try await app.hub.files(model.id)
            choices = model.format == .gguf
                ? HubDecoding.variants(files).map { Choice(id: model.id + ":" + $0.name, title: $0.name, size: $0.size) }
                : [Choice(id: model.id, title: "MLX", size: HubDecoding.weightBytes(files))].filter { $0.size > 0 }
            shape = try? await app.hub.shape(of: model)
            // The largest that is comfortable: more bits, better answers.
            if chosen == nil { chosen = (choices.last { fit($0).verdict == .comfortable } ?? choices.first)?.id }
        } catch HubError.gated, HubError.unauthorized {
            needsTerms = true
        } catch {
            if !Task.isCancelled { problem = AppModel.words(error) }
        }
    }

    /// File names decide part of the command, so it is quoted for the shell.
    static func quoted(_ word: String) -> String {
        word.wholeMatch(of: /[A-Za-z0-9_.:\/=-]+/) != nil ? word : "'" + word.replacing("'", with: #"'\''"#) + "'"
    }
}

private struct ChoiceRow: View {
    let choice: ModelDetail.Choice
    let fit: MemoryFit
    let chosen: Bool
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            HStack {
                Image(systemName: chosen ? "largecircle.fill.circle" : "circle").foregroundStyle(chosen ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                Text(verbatim: choice.title).monospaced()
                Spacer()
                Text(choice.size.formatted(.byteCount(style: .file))).foregroundStyle(.secondary)
                verdict.frame(width: 130, alignment: .leading)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .help(help)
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
