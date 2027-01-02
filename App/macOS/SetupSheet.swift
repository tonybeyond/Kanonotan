import KanonotanKit
import SwiftUI

/// A model for each Mac of the swarm: a large one on one of them, quick ones on the others. Nothing changes before Apply.
struct SetupSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    /// Nil where the Mac is left as it is. Empty until each Mac has answered.
    @State private var picks: [UUID: SwarmPlan.Pick?]?
    @State private var outcomes: [UUID: SwarmControl.Outcome] = [:]
    @State private var isApplying = false
    /// The Mac with the large one, whichever model the user gives it.
    @State private var big: UUID?
    /// Those that the proposal knows, and whether the user changed it.
    @State private var known: Set<UUID> = []
    @State private var isTouched = false

    private var swarm: SwarmControl { app.swarm }
    private var members: [UUID] { [swarm.id] + swarm.peers.map(\.id) }
    private func shelf(_ id: UUID) -> SwarmShelf? { id == swarm.id ? app.shelf() : swarm.shelves[id] ?? nil }
    private func name(_ id: UUID) -> String { id == swarm.id ? String(localized: "This Mac") : swarm.name(of: id) }
    /// Those that Apply would change.
    private var changes: [(UUID, SwarmPlan.Pick)] {
        members.compactMap { id in
            guard let pick = picks?[id] ?? nil, let shelf = shelf(id), !pick.isDone(on: shelf) else { return nil }
            return (id, pick)
        }
    }

    var body: some View {
        Form {
            Section {
                if picks == nil { HStack { ProgressView().controlSize(.small); Text("Asking your Macs what they hold…").foregroundStyle(.secondary) } } else {
                    ForEach(members, id: \.self) { row($0) }
                    ForEach(app.machines.rows) { if case .node(let node) = $0, node.isPaired != true { computer(node) } }
                }
            } header: {
                Text("One Large, the Others Quick")
            } footer: {
                Text("One Mac gets the largest model that it holds with ease, for what is hard. The others get the largest one that reads the start of a Claude Code session within 75 seconds. The size stands for the quality, which Kanonotan does not know: pick another model where you know better.")
            }
            if let big, picks?[big] ?? nil != nil, let called = app.machines.names[big == swarm.id ? Fleet.Member.here : big.uuidString] {
                Section {
                    LabeledContent("For what is hard") { Text(verbatim: called).monospaced().textSelection(.enabled) }
                    LabeledContent("For the rest") { Text(verbatim: ServeSettings.clientName).monospaced().textSelection(.enabled) }
                } header: {
                    Text("Model to ask for")
                } footer: {
                    Text("With the second name, Kanonotan chooses the computer, by the rule of the Computers page. It may be the large one.")
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 620, height: 520)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button(outcomes.isEmpty && !isApplying ? "Cancel" : "Close") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) { Button("Apply") { Task { await apply() } }.disabled(changes.isEmpty || isApplying) }
        }
        .task {
            while !Task.isCancelled {
                await withTaskGroup { group in for peer in swarm.peers { group.addTask { await swarm.lookAtShelf(of: peer.id) } } }
                propose()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// Once all were asked, and again when one that slept answers, as long as the user has changed nothing.
    private func propose() {
        let shelves = Dictionary(uniqueKeysWithValues: members.compactMap { id in shelf(id).map { (id, $0) } })
        guard picks == nil || !isTouched && !isApplying && outcomes.isEmpty && !known.isSuperset(of: shelves.keys) else { return }
        let plan = SwarmPlan(shelves)
        picks = Dictionary(uniqueKeysWithValues: members.map { ($0, plan.picks[$0]) })
        (known, big) = (Set(shelves.keys), plan.picks.first { $0.value.part == .big }?.key)
    }

    @ViewBuilder private func row(_ id: UUID) -> some View {
        let shelf = shelf(id), pick = picks?[id] ?? nil
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent {
                if let shelf, shelf.models.contains(where: { !$0.engines.isEmpty }) {
                    Picker("Model", selection: Binding { pick.map { Key(model: $0.model.key, engine: $0.way.engine) } } set: { choose($0, on: id, shelf) }) {
                        Text("Leave as it is").tag(Key?.none)
                        ForEach(shelf.models, id: \.key) { model in
                            ForEach(model.engines.filter(\.suitsAgents), id: \.self) { way in
                                Text(verbatim: "\(model.title) · \(way.engine?.title ?? "")").tag(Key?.some(Key(model: model.key, engine: way.engine)))
                            }
                        }
                    }
                    .labelsHidden().disabled(isApplying).frame(maxWidth: 380, alignment: .trailing)
                }
            } label: {
                Text(verbatim: name(id))
                switch pick?.part {
                case .big: Text("The large one")
                case .quick: Text("Quick")
                case .quickest: Text("The quickest it has")
                case nil: EmptyView()
                }
            }
            if let pick { Text(Self.words(pick)).font(.callout).monospacedDigit().foregroundStyle(.secondary) }
            if let shelf {
                if !shelf.models.contains(where: { $0.engines.contains(where: \.suitsAgents) }) {
                    Text(shelf.models.isEmpty || shelf.models.contains { !$0.engines.isEmpty } ? "It holds no model that fits with ease: download one from the page of a model." : "Kanonotan 0.22 or later is needed there.").font(.callout).foregroundStyle(.orange)
                }
                state(id, shelf, pick)
            } else if swarm.shelves[id] != nil { Text("Kanonotan 0.22 or later is needed there.").font(.callout).foregroundStyle(.orange) } else { Text("It does not answer").font(.callout).foregroundStyle(.orange) }
        }
    }

    @ViewBuilder private func state(_ id: UUID, _ shelf: SwarmShelf, _ pick: SwarmPlan.Pick?) -> some View {
        if let pick, pick.isDone(on: shelf), shelf.step == .ready { Label("Runs already", systemImage: "checkmark.circle").font(.callout).foregroundStyle(.green) } else {
            switch outcomes[id] {
            case .hindered(.working): Label("It is answering somebody, and was left alone. Apply again later.", systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
            case .hindered(.busy): Label("A test, a comparison or another change is under way there. Try again later.", systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
            case .hindered: Label("This model can no longer start there.", systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
            case .unreachable: Label("It did not answer: check there whether it was done.", systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
            case nil: EmptyView()
            case .done:
                switch shelf.step {
                case .stopped: Text("No model runs there").font(.callout).foregroundStyle(.orange)
                case .starting, .stopping: HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Starting…").font(.callout).foregroundStyle(.secondary) }
                case .failed(let why): Text("Its model failed: \(why)").font(.callout).foregroundStyle(.red).lineLimit(3)
                case .ready: EmptyView()
                }
            }
        }
    }

    /// The setup leaves the PCs as they are: their models are chosen in their rows.
    private func computer(_ node: Node) -> some View {
        let report = app.machines.reports[node.id.uuidString]
        return LabeledContent {
            Text(verbatim: report?.health.map { $0.title ?? $0.model } ?? "–").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        } label: {
            Text(verbatim: node.name)
            if let context = report?.health?.context, context < SwarmPlan.least {
                Text("It has \(context.formatted()) tokens of context, too few for a coding agent: raise it on that computer.").foregroundStyle(.orange)
            } else if let pace = report?.pace, let wait = AgentWait(measured: 1 / pace.read) {
                if wait.level == .fast { Text("Its model is quick: keep it") } else { Text("Its model reads slowly: a smaller one would serve better. Change it on that computer.") }
            } else { Text("Its model is changed on that computer") }
        }
    }

    private struct Key: Hashable { let model: String, engine: Engine? }

    private func choose(_ key: Key?, on id: UUID, _ shelf: SwarmShelf) {
        (outcomes[id], isTouched) = (nil, true)
        guard let key, let model = shelf.models.first(where: { $0.key == key.model }), let way = model.engines.first(where: { $0.engine == key.engine }) else { picks?[id] = .some(nil); return }
        picks?[id] = SwarmPlan.Pick(model, way, id == big ? .big : model.wait?.level == .fast ? .quick : .quickest)
    }

    private static func words(_ pick: SwarmPlan.Pick) -> String {
        let speed = pick.model.wait.map { wait in
            let number = wait.tokensPerSecond.formatted(.number.precision(.significantDigits(1...2)))
            return wait.isMeasured ? String(localized: "reads \(number) tokens/s") : String(localized: "reads about \(number) tokens/s, an estimate")
        }
        return [pick.model.size.formatted(.byteCount(style: .file)), pick.way.context.map { String(localized: "\($0.formatted()) tokens of context") } ?? String(localized: "context chosen by \(pick.way.engine?.title ?? "")"), speed,
                pick.model.isReliable == false ? String(localized: "fails some calls of tools") : nil].compactMap(\.self).joined(separator: " · ")
    }

    /// The others first: this one may be what answers the user meanwhile.
    private func apply() async {
        isApplying = true
        defer { isApplying = false }
        let all = changes
        await withTaskGroup(of: (UUID, SwarmControl.Outcome).self) { group in
            for (id, pick) in all where id != swarm.id {
                group.addTask { (id, await swarm.start(pick.model, with: pick.way.engine, context: pick.way.context, on: id)) }
            }
            for await (id, outcome) in group { outcomes[id] = outcome }
        }
        if let pick = all.first(where: { $0.0 == swarm.id })?.1 {
            outcomes[swarm.id] = app.start(shelved: pick.model.key, engine: pick.way.engine, context: pick.way.context, evenIfWorking: false).map { .hindered($0) } ?? .done
        }
    }
}
