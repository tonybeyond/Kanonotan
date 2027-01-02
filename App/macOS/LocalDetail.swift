import AppKit
import KanonotanKit
import SwiftUI

extension ModelPlace {
    var title: String {
        switch kind {
        case .ollama: "Ollama"
        case .lmStudio: "LM Studio"
        case .splash: "Splash"
        case .folder: folder.lastPathComponent
        }
    }
}

/// The models of one folder, in the sidebar.
struct PlaceSection: View {
    @Environment(AppModel.self) private var app
    let place: ModelPlace

    private var models: [LocalModel] { app.local.models.filter { $0.place == place } }

    var body: some View {
        Section {
            if let disk = place.missingDisk {
                Label("The disk “\(disk)” is not connected.", systemImage: "externaldrive.badge.xmark").foregroundStyle(.secondary).lineLimit(3)
            } else if !place.exists {
                Label("This folder is missing.", systemImage: "questionmark.folder").foregroundStyle(.secondary).lineLimit(3)
            } else if models.isEmpty {
                Text("No model found here.").foregroundStyle(.secondary)
            }
            ForEach(models) { LocalRow(model: $0).tag(AppModel.Item.local($0.id)) }
        } header: {
            Text(verbatim: place.title).help(Text(verbatim: place.folder.path))
        }
    }
}

struct LocalRow: View {
    @Environment(AppModel.self) private var app
    let model: LocalModel

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(model.repository.split(separator: "/").last ?? "").lineLimit(1).truncationMode(.middle)
            HStack(spacing: 8) {
                Text(verbatim: model.variant ?? (model.isMLX ? "MLX" : "GGUF")).lineLimit(1)
                Text(model.size.formatted(.byteCount(style: .file)))
                if !model.isComplete {
                    Label("Files missing", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                } else if model.obstacle != nil, app.engine(for: .local(model)) == .llama {
                    Text(verbatim: Engine.llama.title)
                } else if let obstacle = model.obstacle {
                    Label(obstacle.brief, systemImage: obstacle == .speedUp ? "hare" : "xmark.circle").foregroundStyle(obstacle == .speedUp ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                }
                if model.place.kind != .ollama {
                    Spacer(minLength: 0)
                    DeleteButton(model: .local(model), size: model.size, isSmall: true)
                }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .opacity(app.local.isAway(model) ? 0.5 : 1)
    }
}

/// A model of another app, or of a folder of the user's.
struct LocalDetail: View {
    @Environment(AppModel.self) private var app
    @AppStorage("port") private var port = 8000
    let model: LocalModel

    private var served: Bool { app.server.isRunning && app.server.local?.id == model.id }
    private var away: Bool { app.local.isAway(model) }
    private var engine: Engine? { app.engine(for: .local(model)) }
    private var usable: Bool { model.isComplete && engine != nil && !away && app.local.copy?.model.id != model.id }

    var body: some View {
        Form {
            if let disk = model.place.missingDisk {
                Label("The disk “\(disk)” is not connected.", systemImage: "externaldrive.badge.xmark")
            } else if away {
                Label("This folder is missing.", systemImage: "questionmark.folder")
            } else if !model.isComplete {
                Label("Some files of this model are missing or cannot be read.", systemImage: "exclamationmark.triangle")
            }
            if let obstacle = model.obstacle {
                if engine == .llama { LlamaNote(obstacle: obstacle, recipe: LlamaRecipe.of(model.architecture)) } else {
                    ObstacleSection(obstacle: obstacle)
                    if AppModel.suitsLlama(model), app.llama(for: model) == nil {
                        Section { if let recipe = LlamaRecipe.of(model.architecture) { RecipeMissing(recipe: recipe) } else { LlamaMissing() } }
                    }
                }
            }
            Section {
                if model.page != nil { HubLink(id: model.repository) }
                LabeledContent("Size", value: model.size.formatted(.byteCount(style: .file)))
                LabeledContent("On this Mac") {
                    if let obstacle = model.obstacle, engine == nil { ObstacleLabel(obstacle: obstacle) } else { VerdictLabel(fit: fit) }
                }
                if model.obstacle == nil || engine != nil {
                    FitReason(fit: fit)
                    RoomRow(model: isUnlisted && engine == nil ? .installed(model.name) : .local(model), required: fit.required)
                }
                if model.isSupported != false || engine != nil { WaitRow(wait: app.wait(model.name, shape: model.shape)) }
                ToolRow(score: app.facts[model.name]?.tools)
                LabeledContent("Comes from") {
                    if isUnlisted { Text("Hugging Face cache") } else { Text(verbatim: model.place.title) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: model.id)]) }.disabled(away)
                }
                ForEach(app.local.twins(of: model)) { twin in
                    LabeledContent("Probably the same model") { Text(verbatim: "\(twin.place.title) · \(twin.name)") }
                }
            }
            if !isUnlisted || engine != nil { launch }
            if isUnlisted { unlisted }
            if !isUnlisted { Migration(model: model) }
            if model.isSpeedUp != true, !isUnlisted || engine != nil {
                ModelSettings(id: model.name, maximumContext: model.shape?.maximumContext, architecture: model.architecture, engine: engine ?? .splash, engines: app.engines(for: .local(model)))
            }
        }
        .formStyle(.grouped)
        .navigationTitle(model.repository.split(separator: "/").last.map(String.init) ?? model.name)
        .navigationSubtitle(model.variant ?? (model.isMLX ? "MLX" : "GGUF"))
    }

    private var fit: MemoryFit { app.fit(model.name, size: model.size, shape: model.shape, engine: engine) }
    private var isUnlisted: Bool { model.place.kind == .splash }

    private var unlisted: some View {
        Section {
            if app.library.removing.contains(model.repository) {
                HStack { ProgressView().controlSize(.small); Text("Deleting…") }
            } else {
                HStack {
                    if model.obstacle == nil, app.runtime != nil { Button("Add to Splash", systemImage: "plus.circle") { app.download(model.name) }.buttonStyle(.borderedProminent) }
                    Spacer()
                    DeleteButton(model: .local(model), size: model.size)
                }
            }
            if let failure = app.library.failures[model.repository] {
                Label(AppModel.words(failure), systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
            }
        } footer: {
            Text("These files are in the Hugging Face cache, but are not a model Splash lists.")
        }
    }

    private var launch: some View {
        Section {
            if engine == nil, model.obstacle == nil, app.runtime == nil {
                SplashMissing()
            } else {
                HStack {
                    if served {
                        Button("Show Server") { app.selection = .server }
                    } else {
                        Button("Start", systemImage: "play.fill") { app.start(model, port: port) }
                            .buttonStyle(.borderedProminent).disabled(!usable || !app.canStart)
                        if app.server.isRunning { Text("Stop the running model first.").foregroundStyle(.secondary) }
                    }
                    Spacer()
                    if model.place.kind != .ollama, !isUnlisted { DeleteButton(model: .local(model), size: model.size) }
                }
                if model.place.kind == .ollama { Text("Only Ollama can delete this model: use “ollama rm” in your terminal.").font(.callout).foregroundStyle(.secondary) }
            }
        } footer: {
            if engine == .llama { Text("The model runs from where it is, with llama.cpp.") } else { Text("The model runs from where it is. Its first start takes longer: Splash reads all of it once.") }
        }
    }
}

/// Copies or moves a model to the user's own folder.
struct Migration: View {
    @Environment(AppModel.self) private var app
    let model: LocalModel
    @State private var choosing = false
    @State private var confirming = false

    private var away: Bool { app.local.isAway(model) }
    private var served: Bool {
        app.server.isRunning && (model.place.kind == .splash ? app.server.local == nil && app.server.model == model.name : app.server.local?.id == model.id)
    }

    var body: some View {
        if model.isComplete, model.place.folder.path != app.local.destination?.path { content }
    }

    private var content: some View {
        Section {
            LabeledContent("Your models folder") {
                if let folder = app.local.destination {
                    Text(verbatim: (folder.path as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.head)
                    SettingsLink { Text("Change…") }
                } else {
                    Button("Choose…") { choosing = true }
                }
            }
            if let copy = app.local.copy, copy.model.id == model.id {
                ProgressView(value: copy.fraction) { Text(copy.isMove ? "Moving…" : "Copying…") }
                Button("Cancel") { app.local.cancel() }
            } else if app.local.destination != nil {
                HStack {
                    Button("Copy to This Folder") { app.copy(model, isMove: false) }
                    if model.place.kind != .ollama { Button("Move to This Folder…") { confirming = true }.disabled(served || app.comparison.isRunning) }
                }
                .disabled(away || app.local.copy != nil)
            }
            if let failure = app.local.failures[model.id] {
                Label(AppModel.words(failure), systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
            }
        } header: {
            Text("Copy or move")
        } footer: {
            if model.place.kind == .ollama {
                Text("Several Ollama models can share one file, so only Ollama deletes them: after the copy, use “ollama rm”.")
            } else {
                Text("Every file is checked before the original is touched. On the same disk, a copy takes no extra space.")
            }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { Task { await app.local.setDestination(url) } }
        }
        .confirmationDialog("Move \(model.name)?", isPresented: $confirming) {
            Button("Move") { app.copy(model, isMove: true) }
        } message: {
            if model.place.kind == .splash {
                Text("\(model.size.formatted(.byteCount(style: .file))) are copied and checked. Then Splash deletes the original from the Hugging Face cache, for good.")
            } else {
                Text("\(model.size.formatted(.byteCount(style: .file))) are copied and checked. Then the original goes to the Trash, and \(model.place.title) no longer finds it.")
            }
        }
    }
}
