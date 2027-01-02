import KanonotanKit
import SwiftUI

/// The models of LM Studio on a PC, in its row: which one runs there, and with how much context.
struct StudioControls: View {
    @Environment(AppModel.self) private var app
    let node: Node
    let report: Fleet.Report
    @State private var asked: Wish?

    private struct Wish: Hashable { let model: StudioShelf.Model; let context: Int? }

    private var shelf: StudioShelf? { report.studio }
    private var running: StudioShelf.Model? {
        // The one that gets the requests, where LM Studio holds several.
        shelf?.loaded.first { model in model.loaded.contains { $0.id == report.health?.model } } ?? shelf?.loaded.first
    }

    /// What the running model could have instead of a context too short for an agent.
    private var longer: (model: StudioShelf.Model, context: Int)? {
        guard let model = running, let now = model.loaded.first(where: { $0.id == report.health?.model })?.context, now < 32_768 else { return nil }
        // What the user chose stays.
        let context = node.contexts?[model.key] ?? StudioShelf.suited(to: model, report.needs)
        return context > now ? (model, context) : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if report.isLoading { ProgressView().controlSize(.small) } else if let shelf {
                if longer != nil { Text("Too short for an agent: LM Studio gave this model its usual context").font(.callout).foregroundStyle(.orange) }
                HStack {
                    Menu(running == nil ? "Start a Model" : "Change the Model") {
                        ForEach(shelf.models) { model in
                            Menu { contexts(of: model) } label: {
                                Text(verbatim: model.title)
                                Text(verbatim: model.size.formatted(.byteCount(style: .file)))
                            }
                        }
                    }
                    .fixedSize()
                    .disabled(shelf.models.isEmpty)
                    if let longer { Button("Load It with \(longer.context.formatted()) Tokens") { ask(Wish(model: longer.model, context: node.contexts?[longer.model.key])) } }
                }
                .controlSize(.small)
            }
            switch app.machines.studioOutcomes[node.id] {
            case .refused: Label("LM Studio could not load this model", systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
            case .unreachable: Label("LM Studio did not answer in time", systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
            case .working: Label("It is answering somebody: try again later", systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
            case .done, nil: EmptyView()
            }
        }
        .confirmationDialog("Change the model of \(node.name)?", isPresented: Binding { asked != nil } set: { if !$0 { asked = nil } }, presenting: asked) { wish in
            Button("Change the Model", role: .destructive) { load(wish, evenIfWorking: true) }
        } message: { _ in
            Text("LM Studio first unloads what it holds. The answers under way there are lost, also those for other apps.")
        }
    }

    @ViewBuilder private func contexts(of model: StudioShelf.Model) -> some View {
        let suited = StudioShelf.suited(to: model, report.needs)
        Button { ask(Wish(model: model, context: nil)) } label: {
            Text("Suited to This Model")
            Text("\(suited.formatted()) tokens")
        }
        Section("Context, kept for this model") {
            ForEach(StudioShelf.contexts(of: model), id: \.self) { context in
                Button { ask(Wish(model: model, context: context)) } label: {
                    Text("\(context.formatted()) tokens")
                    if let need = report.needs?.models[model.key]?[context] {
                        if report.needs?.fits(model.key, context) == false { Text("\(need.formatted(.byteCount(style: .memory))): more than its graphics memory, slow") } else { Text(verbatim: need.formatted(.byteCount(style: .memory))) }
                    }
                }
            }
        }
    }

    private func ask(_ wish: Wish) { if running == nil { load(wish) } else { asked = wish } }
    private func load(_ wish: Wish, evenIfWorking: Bool = false) { Task { await app.machines.load(wish.model, context: wish.context, on: node, evenIfWorking: evenIfWorking) } }
}
