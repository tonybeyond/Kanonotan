import KanonotanKit
import SwiftUI

/// The launch settings of one model.
struct SettingsForm: View {
    @Binding var settings: ServeSettings
    let maximumContext: Int?
    /// Nil where nothing is known of the model yet.
    var reasoning: Reasoning?
    /// What it does not have is not shown.
    var engine = Engine.splash
    /// For a model with its own llama.cpp.
    var recipe: LlamaRecipe?

    private var efforts: [String] { reasoning?.choices ?? ["none"] + Reasoning.all }

    /// An effort kept from before that the model does not know counts as none.
    private var effort: Binding<String?> {
        Binding { settings.reasoningEffort.flatMap { efforts.contains($0) ? $0 : nil } } set: { new in
            settings.reasoningEffort = new
            if new == nil { settings.effortForAll = false }
        }
    }

    private var automatic: Text {
        if let usual = reasoning?.usual { return Text("Automatic (\(usual))") }
        return reasoning?.efforts.isEmpty == true ? Text("Automatic (on)") : Text("Automatic")
    }

    private var contexts: [Int] {
        var all = [16, 32, 64, 128, 256, 512, 1024].map { $0 * 1024 }.filter { $0 <= maximumContext ?? .max }
        if let kept = settings.context, !all.contains(kept) { all.append(kept) }
        return all.sorted()
    }

    var body: some View {
        Section("Memory") {
            Picker("Context", selection: $settings.context) {
                Text("Automatic").tag(Int?.none)
                ForEach(contexts, id: \.self) { Text(verbatim: "\($0 / 1024)K").tag(Int?.some($0)) }
            }
            if engine == .splash { NumberRow("Memory limit (GB)", $settings.memoryLimitGB, bad: settings.problems.contains(.memoryLimit)) }
            Picker("Conversation precision", selection: $settings.cachePrecision) {
                Text("Automatic").tag(String?.none)
                Text(verbatim: "int8").tag(String?.some("int8"))
                Text(verbatim: "bf16").tag(String?.some("bf16"))
            }
            if engine == .llama {
                Toggle(isOn: Binding { settings.wholeInMemory == true } set: { settings.wholeInMemory = $0 ? true : nil }) {
                    Text("Lock the model in memory")
                    Text("llama.cpp puts the whole model in memory. Locked, macOS cannot take that memory back for other apps.")
                }
            } else {
                Picker(selection: $settings.wholeInMemory) {
                    Text("Automatic").tag(Bool?.none)
                    Text("Always").tag(Bool?.some(true))
                    Text("As Splash decides").tag(Bool?.some(false))
                } label: {
                    Text("Keep the whole model in memory")
                    Text("Automatic does so where this Mac has the room. Otherwise parts of some models stay on the SSD, and are read when needed.")
                }
            }
            Toggle("Text only", isOn: $settings.textOnly)
            if engine == .splash {
                NumberRow("SSD cache for conversations (GB)", $settings.diskCacheGB, bad: settings.problems.contains(.diskCache))
                Toggle(isOn: $settings.keepsCache) {
                    Text("Keep this cache after a stop")
                    Text("At the next start, your agents go on without having their instructions and conversations read again. It takes space on the SSD, encrypted by Splash.")
                }
                .disabled(settings.diskCacheGB == 0)
            }
            NumberRow("Free the memory after (minutes)", $settings.idleReleaseMinutes, bad: settings.problems.contains(.idleRelease))
        }
        Section("Answers") {
            NumberRow("Temperature", $settings.temperature, bad: settings.problems.contains(.temperature))
            NumberRow("Top P", $settings.topP, bad: settings.problems.contains(.topP))
            NumberRow("Top K", $settings.topK, bad: settings.problems.contains(.topK))
            NumberRow("Min P", $settings.minP, bad: settings.problems.contains(.minP))
            if efforts.isEmpty {
                LabeledContent("Reasoning effort") { Text("The model decides").foregroundStyle(.secondary) }
            } else {
                Picker("Reasoning effort", selection: effort) {
                    automatic.tag(String?.none)
                    ForEach(efforts, id: \.self) { ($0 == "none" ? Text("Off") : Text(verbatim: $0)).tag(String?.some($0)) }
                }
                if effort.wrappedValue != nil, engine == .splash {
                    Toggle(isOn: $settings.effortForAll) {
                        Text("Impose it on the agents")
                        Text("Otherwise an agent that asks for its own effort gets it, as Claude Code does.")
                    }
                }
            }
            NumberRow("Thinking limit (tokens)", $settings.thinkingBudget, bad: settings.problems.contains(.thinkingBudget))
            if let recipe, settings.thinkingBudget == nil { Text("Left on Automatic, it stops thinking after \(recipe.usualThinking.formatted()) tokens: it can otherwise think for minutes about a small request.").font(.callout).foregroundStyle(.secondary) }
        }
        Section("Speed") {
            if let recipe {
                Picker(selection: $settings.loops) {
                    Text("Automatic (\(recipe.usualLoops.formatted()))").tag(Int?.none)
                    ForEach(Array(recipe.loops), id: \.self) { Text($0.formatted()).tag(Int?.some($0)) }
                } label: {
                    Text("Passes through the model")
                    Text("More passes make better answers, and slower ones.")
                }
            }
            NumberRow("Requests at once", $settings.concurrentRequests, bad: settings.problems.contains(.concurrentRequests))
            if engine == .splash {
                Toggle("Use the Neural Engine where it helps", isOn: $settings.neuralEngine)
                SpeedUpRow(name: $settings.speedUpModel)
            }
        }
        if settings != ServeSettings() {
            Button("Restore Defaults") { settings = ServeSettings() }
        }
    }
}

/// Another small model than the one Splash has for the family.
private struct SpeedUpRow: View {
    @Environment(AppModel.self) private var app
    @Binding var name: String?
    @State private var choosing = false

    private var text: Binding<String> {
        Binding { name ?? "" } set: { new in
            let new = new.trimmingCharacters(in: .whitespacesAndNewlines)
            name = new.isEmpty ? nil : new
        }
    }

    var body: some View {
        let model = name.flatMap(SpeedUpModel.init)
        LabeledContent {
            TextField("Speed-up model", text: text, prompt: Text("Automatic")).labelsHidden().foregroundStyle(name != nil && model == nil ? .red : .primary)
            Button("Choose a Folder…", systemImage: "folder") { choosing = true }.labelStyle(.iconOnly).buttonStyle(.plain).help("Choose a Folder…")
        } label: {
            Text("Speed-up model")
            Text("The small model that proposes the next words. Splash has one for each family; for another, give its Hugging Face name or its folder. It must be a DFlash2 model made for this one.")
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { name = url.path }
        }
        switch model {
        case .repository(let repository):
            if let download = app.library.current, download.id == repository {
                DownloadProgress(download: download)
            } else if model?.files == nil {
                LabeledContent("This speed-up model is not on this Mac.") {
                    Button("Download", systemImage: "arrow.down.circle") { app.fetchSpeedUp(repository) }.disabled(app.runtime == nil || app.library.waiting.contains(repository))
                }
                if let failure = app.library.failures[repository] {
                    Label(AppModel.words(failure), systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
                }
            }
        case .folder: if model?.files == nil { Label("This folder has no speed-up model.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
        case nil: EmptyView()
        }
    }
}

/// An optional number: an empty field leaves the choice to Splash.
private struct NumberRow<Value: LosslessStringConvertible & Equatable & SendableMetatype>: View {
    let title: LocalizedStringKey
    @Binding var value: Value?
    let bad: Bool
    @State private var text = ""

    init(_ title: LocalizedStringKey, _ value: Binding<Value?>, bad: Bool) {
        (self.title, self._value, self.bad) = (title, value, bad)
    }

    private var parsed: Value? { Value(text.trimmingCharacters(in: .whitespaces).replacing(",", with: ".")) }

    var body: some View {
        TextField(title, text: $text, prompt: Text("Automatic"))
            .foregroundStyle(bad || (!text.isEmpty && parsed == nil) ? .red : .primary)
            .onAppear { text = value.map(String.init) ?? "" }
            .onChange(of: text) { value = parsed }
            .onChange(of: value) { if value != parsed { text = value.map(String.init) ?? "" } }
    }
}
