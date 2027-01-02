import KanonotanKit
import SwiftUI

/// A thing Splash can serve: a GGUF variant, or a whole MLX repository.
struct Choice: Identifiable, Hashable {
    let id: String
    let title: String
    let size: Int64
    /// Its GGUF files, by their paths in the repository.
    var files: [String] = []
    var hasMTP = false
    /// Why Splash does not read its format.
    var obstacle: EngineSupport.Obstacle?
    var isReadable: Bool { obstacle == nil }
}

/// A model to try, with the variant that suits this Mac.
struct Suggestion: Identifiable, Hashable {
    let model: HubModel
    let choice: Choice
    let shape: ModelShape?
    var id: String { model.id }
}

extension AppModel {
    /// Those the documentation of Splash names, and a 2-bit one that small Macs can hold, tried with Kanonotan.
    static let suggested = [
        "unsloth/Qwen4-35B-A3B-GGUF", "unsloth/Qwen3.6-35B-A3B-GGUF", "unsloth/Qwen3.8-27B-GGUF",
        "prism-ml/Ternary-Bonsai-2.5-27B-GGUF", "unsloth/flint-GGUF", "unsloth/Ornith-1.5-122B-GGUF",
    ]

    func choices(of model: HubModel) async throws -> [Choice] {
        let files = try await hub.files(model.id)
        guard model.format == .gguf else { return [Choice(id: model.id, title: "MLX", size: HubDecoding.weightBytes(files))].filter { $0.size > 0 } }
        let variants = HubDecoding.variants(files)
        // Of the few whose name leaves a doubt; without an answer, the name alone counts.
        var rotated: Set<String> = []
        for variant in variants where EngineSupport.mayBeRotated(variant: variant.name) {
            if let file = variant.files.first, (try? await hub.isRotated(file, of: model.id)) == true { rotated.insert(variant.name) }
        }
        return variants.map {
            Choice(id: ([model.id] + [$0.selector].compactMap(\.self)).joined(separator: ":"), title: $0.name, size: $0.size, files: $0.files.map(\.path), hasMTP: $0.hasMTP,
                   obstacle: EngineSupport.obstacle(variant: $0.name, isRotated: rotated.contains($0.name)))
        }
    }

    /// The largest that is comfortable: more bits, better answers.
    func best(of choices: [Choice], shape: ModelShape?) -> Choice? {
        choices.last { $0.isReadable && !$0.hasMTP && fit($0.id, size: $0.size, shape: shape).verdict == .comfortable }
    }

    /// For llama.cpp. Not one in 16 bits where there is another: it writes much slower, for hardly better answers.
    func bestForLlama(of choices: [Choice], shape: ModelShape?) -> Choice? {
        let light = choices.filter { $0.title.firstMatch(of: /F(16|32)/) == nil }, all = light.isEmpty ? choices : light
        return all.last { fit($0.id, size: $0.size, shape: shape, engine: .llama).verdict == .comfortable } ?? all.first
    }

    /// Nil where no good variant is comfortable on this Mac.
    func suggestion(_ id: String) async throws -> Suggestion? {
        let model = try await hub.model(id)
        let choices = try await choices(of: model), shape = try? await hub.shape(of: model)
        guard EngineSupport.loads(model, shape: shape) != false, let best = best(of: choices, shape: shape) else { return nil }
        // At one bit a model loses too much to be the one to try first.
        guard best.title.firstMatch(of: /Q1_/) == nil else { return nil }
        return Suggestion(model: model, choice: best, shape: shape)
    }
}

struct SuggestionsView: View {
    @Environment(AppModel.self) private var app

    /// The quickest for agents first.
    private var sorted: [Suggestion] {
        app.suggestions.sorted { app.wait($0.choice.id, shape: $0.shape)?.tokensPerSecond ?? 0 > app.wait($1.choice.id, shape: $1.shape)?.tokensPerSecond ?? 0 }
    }

    var body: some View {
        Form {
            Section {
                ForEach(sorted) { SuggestionRow(suggestion: $0) }
                switch app.suggesting {
                case .running: HStack { ProgressView().controlSize(.small); Text("Looking at what suits this Mac…").foregroundStyle(.secondary) }
                case .failed(let reason):
                    Label(reason, systemImage: "wifi.exclamationmark")
                    Button("Try Again") { Task { await app.suggest() } }
                case .idle: if app.suggestions.isEmpty { Text("None of the suggested models runs well on this Mac.").foregroundStyle(.secondary) }
                }
            } footer: {
                Text("Models that Splash knows well, each in the largest variant that runs well on this Mac. The quickest for coding agents come first. Search Hugging Face for the others.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Suggestions")
        .task { if app.suggestions.isEmpty { await app.suggest() } }
    }
}

private struct SuggestionRow: View {
    @Environment(AppModel.self) private var app
    let suggestion: Suggestion

    var body: some View {
        let choice = suggestion.choice
        LabeledContent {
            VStack(alignment: .trailing, spacing: 3) {
                VerdictLabel(fit: app.fit(choice.id, size: choice.size, shape: suggestion.shape))
                WaitLabel(wait: app.wait(choice.id, shape: suggestion.shape))
            }
            HubLink(id: suggestion.model.id, isShort: true)
            Button("See") { app.selection = .hub(suggestion.model) }
        } label: {
            Text(verbatim: suggestion.model.name)
            HStack(spacing: 8) {
                Text(verbatim: suggestion.model.owner)
                Text(verbatim: choice.title)
                Text(choice.size.formatted(.byteCount(style: .file)))
                PresenceLabel(isHere: app.library.installed.contains { $0.id == choice.id })
            }
        }
    }
}
