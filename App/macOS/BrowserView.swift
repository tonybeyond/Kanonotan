import KanonotanKit
import SwiftUI

struct BrowserView: View {
    @Environment(AppModel.self) private var app
    @State private var selection: HubModel?

    var body: some View {
        @Bindable var app = app
        NavigationSplitView {
            List(app.results, selection: $selection) { model in
                ModelRow(model: model).tag(model)
            }
            .overlay {
                if case .failed(let reason) = app.searching {
                    ContentUnavailableView("Search failed", systemImage: "wifi.exclamationmark", description: Text(reason))
                } else if app.results.isEmpty {
                    if app.searching == .running { ProgressView() } else if app.query.isEmpty {
                        ContentUnavailableView("Find a model", systemImage: "magnifyingglass", description: Text("Search GGUF and MLX models on Hugging Face."))
                    } else { ContentUnavailableView.search(text: app.query) }
                }
            }
            .searchable(text: $app.query, placement: .sidebar, prompt: "Search Hugging Face")
            .task(id: app.query) { await app.search() }
            .navigationSplitViewColumnWidth(min: 280, ideal: 340)
        } detail: {
            if let selection {
                ModelDetail(model: selection).id(selection.id)
            } else {
                ContentUnavailableView {
                    Label("No model selected", systemImage: "cpu")
                } description: {
                    Text("\(app.mac.chip), \(app.mac.memory.formatted(.byteCount(style: .memory))) of memory, of which a model may use \(app.mac.gpuLimit.formatted(.byteCount(style: .memory))).")
                }
            }
        }
    }
}

private struct ModelRow: View {
    let model: HubModel

    var body: some View {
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
                if EngineSupport.loads(model) == false {
                    Label("Not supported", systemImage: "xmark.circle").foregroundStyle(.orange)
                }
            }
            .font(.caption).foregroundStyle(.secondary).labelStyle(.titleAndIcon)
        }
        .padding(.vertical, 2)
    }
}
