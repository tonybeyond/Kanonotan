import KanonotanKit
import SwiftUI

struct BrowserView: View {
    @Environment(AppModel.self) private var app

    @State private var addingFolder = false

    private var searching: Bool { !app.query.trimmingCharacters(in: .whitespaces).isEmpty }

    /// The downloaded models that the search names.
    private var matches: [InstalledModel] {
        let words = app.query.split(separator: " ")
        return app.library.installed.filter { model in words.allSatisfy { model.id.localizedCaseInsensitiveContains($0) } }
    }

    var body: some View {
        @Bindable var app = app
        NavigationSplitView {
            List(selection: $app.selection) {
                ServerRow().tag(AppModel.Item.server)
                Label("Computers", systemImage: "point.3.connected.trianglepath.dotted").tag(AppModel.Item.machines)
                Label("Compare", systemImage: "rectangle.split.2x1").tag(AppModel.Item.comparison)
                Label("History", systemImage: "clock.arrow.circlepath").tag(AppModel.Item.history)
                Label("Suggestions", systemImage: "sparkle.magnifyingglass").tag(AppModel.Item.suggestions)
                if searching {
                    if !matches.isEmpty {
                        Section("Downloaded on This Mac") { ForEach(matches) { InstalledRow(model: $0).tag(AppModel.Item.installed($0.id)) } }
                    }
                    Section("On Hugging Face") {
                        ForEach(app.results) { ModelRow(model: $0).tag(AppModel.Item.hub($0)) }
                        if !matches.isEmpty, app.results.isEmpty {
                            if case .failed(let reason) = app.searching { Text(reason).foregroundStyle(.secondary) } else if app.searching == .running { ProgressView().controlSize(.small) } else { Text("No model found here.").foregroundStyle(.secondary) }
                        }
                    }
                } else {
                    Section("Downloaded on This Mac") {
                        ForEach(app.library.installed) { InstalledRow(model: $0).tag(AppModel.Item.installed($0.id)) }
                        if app.library.installed.isEmpty {
                            Text("Open Suggestions, or search Hugging Face, to download a first model.").foregroundStyle(.secondary).lineLimit(3)
                        }
                    }
                    ForEach(app.local.places.filter { $0.kind != .splash }) { PlaceSection(place: $0) }
                    if !app.unlisted.isEmpty {
                        Section("Also in the Hugging Face Cache") { ForEach(app.unlisted) { LocalRow(model: $0).tag(AppModel.Item.local($0.id)) } }
                    }
                    Button("Add a Folder of Models…", systemImage: "folder.badge.plus") { addingFolder = true }.buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .fileImporter(isPresented: $addingFolder, allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result { Task { await app.local.add(url) } }
            }
            .overlay {
                if searching, matches.isEmpty {
                    if case .failed(let reason) = app.searching {
                        ContentUnavailableView("Search failed", systemImage: "wifi.exclamationmark", description: Text(reason))
                    } else if app.results.isEmpty {
                        if app.searching == .running { ProgressView() } else { ContentUnavailableView.search(text: app.query) }
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { VStack(spacing: 0) { DownloadBar(); MacGauge() } }
            .task { await app.watchLoad() }
            .searchable(text: $app.query, placement: .sidebar, prompt: "Search Hugging Face")
            .task(id: app.query) { await app.search() }
            .navigationSplitViewColumnWidth(min: 280, ideal: 340)
        } detail: {
            switch app.selection {
            case .hub(let model): ModelDetail(model: model).id(model.id)
            case .installed(let id):
                if let model = app.library.installed.first(where: { $0.id == id }) { InstalledDetail(model: model).id(id) } else { ServerView() }
            case .local(let id):
                if let model = app.local.models.first(where: { $0.id == id }) { LocalDetail(model: model).id(id) } else { ServerView() }
            case .comparison: ComparisonView()
            case .suggestions: SuggestionsView()
            case .history: HistoryView()
            case .machines: MachinesView()
            case .server, nil: ServerView()
            }
        }
        .alert("Start the last model again?", isPresented: Binding { app.offered != nil } set: { if !$0 { app.answerOffer(start: nil) } }, presenting: app.offered) { model in
            Button("Start") { app.answerOffer(start: model) }.keyboardShortcut(.defaultAction)
            Button("Always") { app.answerOffer(start: model, always: true) }
            Button("Not Now", role: .cancel) { app.answerOffer(start: nil) }
        } message: { model in
            Text("\(model.title)\n\nWith “Always”, it starts by itself each time Kanonotan opens. You can change this in Settings.")
        }
    }
}

private struct ServerRow: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        HStack {
            Label("Server", systemImage: "server.rack")
            Spacer()
            Circle().fill(app.server.state.color).frame(width: 8, height: 8).accessibilityLabel(app.server.state.title)
        }
    }
}

private struct InstalledRow: View {
    let model: InstalledModel

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(model.repository.split(separator: "/").last ?? "").lineLimit(1).truncationMode(.middle)
            HStack(spacing: 8) {
                Text(verbatim: model.variant ?? "MLX")
                Text(model.size.formatted(.byteCount(style: .file)))
                if model.isComplete { PresenceLabel(isHere: true) } else { Label("Files missing", systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                Spacer(minLength: 0)
                DeleteButton(model: .installed(model.id), size: model.size, isSmall: true)
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .contextMenu { HubLink(id: model.repository, isShort: true) }
    }
}

/// The download under way, wherever the user is in the app.
private struct DownloadBar: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        if let download = app.library.current {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(verbatim: download.id).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Cancel", systemImage: "xmark.circle.fill") { app.library.cancel(download.id) }
                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                }
                DownloadProgress(download: download)
                if !app.library.waiting.isEmpty { Text("\(app.library.waiting.count) waiting").foregroundStyle(.secondary) }
            }
            .font(.caption)
            .padding(10)
            .background(.regularMaterial, in: .rect(cornerRadius: 10))
            .padding(8)
        }
    }
}

struct DownloadProgress: View {
    let download: ModelLibrary.Download

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let fraction = download.fraction { ProgressView(value: fraction) } else { ProgressView().progressViewStyle(.linear) }
            HStack {
                if download.fraction == nil {
                    Text("Checking the model…")
                } else {
                    Text("\(download.done.formatted(.byteCount(style: .file))) of \(download.total.formatted(.byteCount(style: .file)))").monospacedDigit()
                    // Splash speeds a model up with a small second one.
                    if download.id.prefix(while: { $0 != ":" }) != download.repository { Text("Speed-up model") }
                }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct ModelRow: View {
    @Environment(AppModel.self) private var app
    let model: HubModel

    var body: some View {
        let places = app.places(of: model.id)
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text(model.name).lineLimit(1).truncationMode(.middle)
                if model.gate != .open {
                    Image(systemName: "lock.fill").font(.caption).foregroundStyle(.secondary).accessibilityLabel("Needs approval")
                }
            }
            HStack(spacing: 8) {
                Text(model.owner).lineLimit(1)
                Text(verbatim: model.format.rawValue.uppercased())
                Label(model.downloads.formatted(.number.notation(.compactName)), systemImage: "arrow.down")
            }
            .font(.caption).foregroundStyle(.secondary).labelStyle(.titleAndIcon)
            let obstacle = EngineSupport.obstacle(model)
            if !places.isEmpty { PresenceLabel(isHere: true).font(.caption).help(Text(verbatim: places.formatted())) } else if obstacle == nil { PresenceLabel(isHere: false).font(.caption) }
            if let obstacle {
                Label(obstacle.brief, systemImage: "xmark.circle").font(.caption).foregroundStyle(.orange).lineLimit(1).help(obstacle.reason)
            }
        }
        .padding(.vertical, 2)
        .contextMenu { HubLink(id: model.id, isShort: true) }
    }
}
