import KanonotanKit
import SwiftUI

extension AppModel: SwarmHouse {
    var peers: [Node] { machines.paired }
    func secret(of peer: UUID) -> String? { machines.secret(of: peer) }
    func keep(_ peer: Node, secret: String?) throws { try machines.keepPaired(peer, secret: secret) }
    func forget(_ peer: UUID) throws { try machines.forgetPaired(peer) }
    func open(to gate: SwarmGate?) { network.open(to: gate) }
    func own(_ id: UUID) -> SwarmPeer? { network.own(id) }

    func play(_ role: SwarmControl.Role, refusal: String?) {
        if server.refusal != refusal { server.refusal = refusal }
        machines.play(isPrimary: role == .primary, refusal: refusal)
        aim()
        // The apps of this Mac still reach Splash itself: the model starts again behind the lock, once nobody waits for an answer.
        if server.isOpenDespiteRefusal, server.state == .ready, server.testing == nil, server.isIdle { restart(port: server.port) }
    }

    func room(for model: SwarmModel) -> SwarmRoom {
        let step: SwarmRoom.Step = if let current = library.current, current.id == model.id { .running(current.fraction) }
            else if library.waiting.contains(model.id) { .waiting }
            else if library.installed.contains(where: { $0.id == model.id && $0.isComplete }) { .installed }
            else if let failure = library.failures[model.id] { .failed(Self.words(failure)) } else { .absent }
        // Splash adds up to 5 GB of its own.
        return SwarmRoom(verdict: fit(model.id, size: model.size, shape: model.shape).verdict, hasDisk: library.freeSpace.map { $0 > model.size + 6_000_000_000 } ?? true, hasSplash: runtime != nil, step: step)
    }

    func download(_ model: SwarmModel) { download(model.id) }
    func cancel(_ model: String) { library.cancel(model) }
    func currentLoad() -> (load: MacLoad, isWorking: Bool) { (freshLoad(), server.isRunning && !server.isIdle) }

    func shelf() -> SwarmShelf {
        let all = startable
        let step: SwarmShelf.Step = switch server.state {
        case .stopped: isChanging ? .stopping : .stopped
        case .starting(let share): .starting(share)
        // It is about to stop, for another or for itself with other settings.
        case .ready, .recovering: isChanging ? .stopping : .ready
        case .stopping: .stopping
        case .failed(let why): .failed(String(why.prefix(400)))
        }
        let served = all.first(where: isServing)
        let models = all.map { model in
            let usual = engine(for: model), ways = engines(for: model).sorted { $0 == usual && $1 != usual }
            return SwarmShelf.Model(key: model.key, title: model.title, size: size(of: model), verdict: fit(model).verdict, ways: ways.map { way(of: model, with: $0) },
                                    wait: wait(model.name, shape: shape(of: model)), isReliable: facts[model.name]?.tools?.isReliable)
        }
        return SwarmShelf(models: models, step: step, title: served?.title ?? (server.isRunning ? server.model : nil), key: served?.key,
                          engine: server.isRunning ? server.engine : nil, context: served.flatMap { context(of: $0, with: server.engine, settings: server.settings) }, update: ownVersion)
    }

    /// The user of each Mac decides for it.
    static let allowsUpdatesKey = "allowsRemoteUpdates"

    var ownVersion: SwarmUpdate {
        let info = Bundle.main.infoDictionary ?? [:]
        return SwarmUpdate(version: info["CFBundleShortVersionString"] as? String ?? "", build: (info["CFBundleVersion"] as? String).flatMap(Int.init) ?? 0,
                           isAllowed: UserDefaults.standard.bool(forKey: Self.allowsUpdatesKey), hasFeed: appUpdater != nil, step: appUpdater?.remote ?? .idle)
    }

    func update() -> SwarmObstacle? {
        guard let appUpdater else { return .noFeed }
        guard UserDefaults.standard.bool(forKey: Self.allowsUpdatesKey) else { return .notAllowed }
        return appUpdater.updateFromAfar() ? nil : .busy
    }

    /// Whether the app can quit and open again with nothing lost: no answer, no download, no test.
    var isQuiet: Bool {
        if case .starting = server.state { return false }
        return (!server.isRunning || server.isIdle) && server.testing == nil && !comparison.isRunning && !isChanging && library.current == nil && library.waiting.isEmpty && local.copy == nil
            // The answers of the others pass through this one.
            && machines.reports.values.allSatisfy { $0.running == 0 }
    }

    func start(shelved key: String, engine asked: Engine?, context: Int?, evenIfWorking: Bool) -> SwarmObstacle? {
        // Only what this Mac itself would propose.
        guard let model = startable.first(where: { $0.key == key }) else { return .gone }
        if let asked, !engines(for: model).contains(asked) { return .gone }
        let serves = isServing(model)
        let context = context.map { min($0, shape(of: model)?.maximumContext ?? .max) }
        guard !isChanging, !serves || server.state != .stopping else { return .busy }
        // The user may have changed the settings since it started.
        let kept = self.context(of: model, with: asked ?? engine(for: model)), now = serves ? self.context(of: model, with: server.engine, settings: server.settings) : kept
        let isOther = context.map { $0 != now } ?? false
        guard !serves || asked != nil && asked != server.engine || isOther else { return nil }
        if let context, !(SwarmPlan.least...1 << 24).contains(context) { return .gone }
        // The app is about to quit.
        guard appUpdater?.remote != .installing else { return .busy }
        if let obstacle = obstacle(evenIfWorking) { return obstacle }
        guard fit(model, with: asked, context: context).verdict != .tooLarge else { return .tooLarge }
        let port = UserDefaults.standard.object(forKey: "port") as? Int ?? 8000
        // Kept as if it were chosen on the page of the model here: it then starts again with the same one.
        if let asked, asked != engine(for: model) { settings(for: model.name).wrappedValue.engine = asked }
        if let context, context != kept { settings(for: model.name).wrappedValue.context = context }
        if server.isRunning { change(to: model, port: port, again: serves) } else { launch(model, port: port) }
        return nil
    }

    func stop(evenIfWorking: Bool) -> SwarmObstacle? {
        guard server.isRunning else { return nil }
        if let obstacle = obstacle(evenIfWorking) { return obstacle }
        if server.state != .stopping { Task { await server.stop() } }
        return nil
    }

    private func obstacle(_ evenIfWorking: Bool) -> SwarmObstacle? {
        if comparison.isRunning || isChanging || server.testing != nil { return .busy }
        return server.isRunning && !server.isIdle && !evenIfWorking ? .working : nil
    }

    private func size(of model: Startable) -> Int64 {
        switch model {
        case .installed(let id): library.installed.first { $0.id == id }?.size ?? cached(id)?.size ?? 0
        case .local(let model): model.size
        }
    }

    private func shape(of model: Startable) -> ModelShape? { switch model { case .installed(let id): cached(id)?.shape; case .local(let model): model.shape } }

    /// The one it starts with. Nil where nothing is set and the engine chooses, as Splash does.
    private func context(of model: Startable, with engine: Engine?, settings other: ServeSettings? = nil) -> Int? {
        SwarmPlan.start(chosen: (other ?? settings[model.name])?.context, usual: Self.defaultContext, maximum: shape(of: model)?.maximumContext, isOpen: engine != .llama)
    }

    private func way(of model: Startable, with engine: Engine) -> SwarmShelf.Way {
        let advice = SwarmPlan.advice(chosen: context(of: model, with: engine), usual: Self.defaultContext, maximum: shape(of: model)?.maximumContext) { fit(model, with: engine, context: $0).verdict == .comfortable }
        return .init(engine, verdict: fit(model, with: engine).verdict, context: advice.context, suitsAgents: advice.suitsAgents)
    }

    private func fit(_ model: Startable, with engine: Engine? = nil, context: Int? = nil) -> MemoryFit {
        var other = settings[model.name] ?? ServeSettings()
        if let context { other.context = context }
        return fit(model.name, size: size(of: model), shape: shape(of: model), settings: other, engine: engine ?? self.engine(for: model))
    }
}

/// In the row of a paired Mac: the model that it runs, and those it can start.
struct ShelfControls: View {
    @Environment(AppModel.self) private var app
    let peer: Node
    /// Whether the row tells the model already.
    let isTold: Bool
    @State private var asked: Asked?
    @State private var isAsking = false
    @State private var problem: LocalizedStringKey?

    /// What waits for the word of the user, as the model answers somebody.
    private enum Asked: Hashable { case start(SwarmShelf.Model, Engine?), stop, update }

    private var shelf: SwarmShelf? { app.swarm.shelves[peer.id] ?? nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let shelf {
                told(shelf)
                HStack {
                    Menu(shelf.isRunning ? "Change the Model" : "Start a Model") {
                        choices(on: shelf)
                    }
                    .fixedSize()
                    .disabled(shelf.models.isEmpty || shelf.step == .stopping || isAsking)
                    if shelf.isRunning { Button("Stop", systemImage: "stop.fill") { act(.stop) }.disabled(shelf.step == .stopping || isAsking) }
                }
                .controlSize(.small)
                updating(shelf.update)
                if shelf.models.isEmpty { Text("It has no model to start").font(.callout).foregroundStyle(.secondary) }
            } else if app.swarm.shelves[peer.id] != nil {
                Text("It does not tell its models: Kanonotan 0.20 or later is needed there").font(.callout).foregroundStyle(.secondary)
            }
            if let problem { Label(problem, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange) }
        }
        .task(id: peer.id) {
            while !Task.isCancelled {
                if app.server.isSeen { await app.swarm.lookAtShelf(of: peer.id) }
                try? await Task.sleep(for: .seconds(shelf?.isMoving == true || shelf?.update.isMoving == true ? 2 : 5))
            }
        }
        // The requests go there as soon as its model is ready.
        .onChange(of: shelf?.step == .ready ? shelf?.key ?? shelf?.title : nil) { Task { await app.machines.refresh() } }
        .confirmationDialog("\(peer.name) is answering somebody", isPresented: Binding { asked != nil } set: { if !$0 { asked = nil } }, presenting: asked) { asked in
            Button(asked == .stop ? "Stop Anyway" : "Change Anyway", role: .destructive) { act(asked, evenIfWorking: true) }
        } message: { _ in
            Text("Its model stops now, and the answers under way are lost.")
        }
    }

    private func choices(on shelf: SwarmShelf) -> some View {
        ForEach(shelf.models, id: \.key) { model in
            if model.engines.count > 1 { engines(of: model, on: shelf) } else {
                Button { act(.start(model, model.engines.first?.engine)) } label: {
                    Text(verbatim: model.title)
                    if model.fit == .tooLarge { Text("Too large for its memory") } else { Text(verbatim: size(of: model)) }
                }
                .disabled(model.fit == .tooLarge || shelf.isRunning && model.key == shelf.key)
            }
        }
    }

    private func size(of model: SwarmShelf.Model) -> String {
        ([model.size.formatted(.byteCount(style: .file))] + (model.engines.count == 1 ? model.engines.compactMap(\.engine?.title) : [])).joined(separator: " · ")
    }

    /// Where two engines can run the model.
    private func engines(of model: SwarmShelf.Model, on shelf: SwarmShelf) -> some View {
        Menu {
            Section("Engine, kept there for this model") {
                ForEach(model.engines, id: \.self) { way in
                    let isRunning = shelf.isRunning && model.key == shelf.key && way.engine == shelf.engine
                    Button { act(.start(model, way.engine)) } label: {
                        Text(verbatim: way.engine?.title ?? "")
                        if isRunning { Text("Runs now") } else if way.fit == .tooLarge { Text("Too large for its memory") } else if way == model.engines.first { Text("Used by itself") }
                    }
                    .disabled(way.fit == .tooLarge || isRunning)
                }
            }
        } label: {
            Text(verbatim: model.title)
            Text(verbatim: size(of: model))
        }
        .disabled(model.engines.allSatisfy { $0.fit == .tooLarge })
    }

    @ViewBuilder private func told(_ shelf: SwarmShelf) -> some View {
        let title = shelf.title ?? ""
        switch shelf.step {
        case .starting(let share):
            HStack(spacing: 6) {
                if let share { ProgressView(value: min(max(share, 0), 1)).frame(width: 90) } else { ProgressView().controlSize(.small) }
                Text("Starting \(title)…").lineLimit(1).truncationMode(.middle)
            }
            .font(.callout).foregroundStyle(.secondary)
        case .stopping: Text("Stopping its model…").font(.callout).foregroundStyle(.secondary)
        case .ready: if !isTold { Text("It runs \(title)").font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
        case .failed(let why): Text("Its model failed: \(why)").font(.callout).foregroundStyle(.red).lineLimit(3).textSelection(.enabled)
        case .stopped: EmptyView()
        }
    }

    /// Only where the two versions differ, or while it changes.
    @ViewBuilder private func updating(_ there: SwarmUpdate) -> some View {
        let here = app.ownVersion, isOlder = there.build < here.build
        switch there.step {
        case .checking: Text("Looking for its update…").font(.callout).foregroundStyle(.secondary)
        case .downloading(let share):
            HStack(spacing: 6) {
                if let share { ProgressView(value: min(max(share, 0), 1)).frame(width: 90) } else { ProgressView().controlSize(.small) }
                Text("Downloading its update…")
            }
            .font(.callout).foregroundStyle(.secondary)
        case .waiting: Text("Its update waits until nothing is under way there").font(.callout).foregroundStyle(.secondary)
        case .installing: Text("It installs its update, then opens again…").font(.callout).foregroundStyle(.secondary)
        case .idle, .upToDate, .gaveUp, .failed:
            if isOlder {
                HStack {
                    Text("Kanonotan \(there.version) there, \(here.version) here").font(.callout).foregroundStyle(.secondary)
                    if there.isAllowed, there.hasFeed { Button("Update It", systemImage: "arrow.down.circle") { act(.update) }.controlSize(.small).disabled(isAsking) }
                }
                if !there.hasFeed { Text("It was built from source: update it there.").font(.callout).foregroundStyle(.secondary) }
                else if !there.isAllowed { Text("To update it from here, turn on “Allow updates from the other Macs” on its Computers page.").font(.callout).foregroundStyle(.secondary) }
            } else if there.build > here.build { Text("Kanonotan \(there.version) there, newer than \(here.version) here").font(.callout).foregroundStyle(.secondary) }
            switch there.step {
            case .failed(let why): Text("Its update failed: \(why)").font(.callout).foregroundStyle(.orange).lineLimit(3).textSelection(.enabled)
            case .gaveUp: Text("Its update gave up: something was under way there for an hour").font(.callout).foregroundStyle(.orange)
            case .upToDate: if isOlder { Text("It found no newer version online").font(.callout).foregroundStyle(.secondary) }
            default: EmptyView()
            }
        }
    }

    private func act(_ what: Asked, evenIfWorking: Bool = false) {
        (problem, isAsking) = (nil, true)
        Task {
            defer { isAsking = false }
            let outcome = switch what {
            case .start(let model, let engine): await app.swarm.start(model, with: engine, on: peer.id, evenIfWorking: evenIfWorking)
            case .stop: await app.swarm.stop(on: peer.id, evenIfWorking: evenIfWorking)
            case .update: await app.swarm.update(peer.id)
            }
            switch outcome {
            // It answered before the change began.
            case .done: await app.swarm.lookAtShelf(of: peer.id)
            case .hindered(.working): asked = what
            case .hindered(.busy) where what == .update: problem = "It cannot update now: a check of its own is under way, or a window waits for an answer there."
            case .hindered(.busy): problem = "A test, a comparison or another change is under way there. Try again later."
            case .hindered(.gone): problem = "This model can no longer start there."
            case .hindered(.tooLarge): problem = "This model is too large for its memory."
            case .hindered(.notAllowed): problem = "Updates from the other Macs are off there."
            case .hindered(.noFeed): problem = "It was built from source: update it there."
            case .unreachable: problem = "It did not answer: check there whether it was done."
            }
        }
    }
}

extension SwarmControl {
    func name(of id: UUID) -> String { id == self.id ? Machines.ownName : peers.first { $0.id == id }?.name ?? "" }

    static func words(_ error: any Error) -> String {
        switch error as? Failure {
        case .closed: String(localized: "This Mac cannot be reached now: it is on no private network, or the keychain refused its certificate.")
        case .notACode: String(localized: "This code is not complete. It has 16 letters and digits.")
        case .notAnAddress: String(localized: "This address is not one.")
        case .itself: String(localized: "This is the address of this Mac.")
        case .pairing(.unreachable): String(localized: "No Mac shows a code at this address. Check that the other one still shows it, with Kanonotan 0.17 or later.")
        case .pairing(.wrongCode): String(localized: "The other Mac refuses this code. Check it, or show a new one there.")
        case .pairing(.refused(Pairing.isItself)): String(localized: "This is the address of this Mac.")
        case .pairing(.refused(Pairing.hasOthers)): String(localized: "Each of the two Macs is in a swarm already. Leave one of the swarms first.")
        case .pairing(.refused(let why)): String(localized: "The other Mac refused: \(why)")
        case nil: error is TokenStore.Failure ? String(localized: "The keychain refused the key.") : error.localizedDescription
        }
    }
}

/// On the page of the computers.
struct SwarmSection: View {
    @Environment(AppModel.self) private var app
    @State private var isJoining = false
    @State private var isLeaving = false
    @State private var problem: String?
    @AppStorage(AppModel.allowsUpdatesKey) private var allowsUpdates = false

    private var swarm: SwarmControl { app.swarm }
    private var hasTrouble: Bool { if case .secondary(let primary) = swarm.role { swarm.troubles[primary] != nil } else { false } }

    var body: some View {
        Section {
            if swarm.role != .alone {
                Picker(selection: Binding { swarm.order.primary } set: { swarm.choose($0) }) {
                    Text("Each Mac").tag(UUID?.none)
                    Text("This Mac only").tag(UUID?.some(swarm.id))
                    ForEach(swarm.peers) { peer in Text("\(peer.name) only").tag(UUID?.some(peer.id)) }
                } label: {
                    Text("Your agents ask")
                    Text("The one you choose is the primary. The others then only take the requests it gives them.")
                }
            }
            if swarm.role != .alone, app.appUpdater != nil {
                Toggle(isOn: $allowsUpdates) {
                    Text("Allow updates from the other Macs")
                    Text("They can then have this Mac install the latest Kanonotan from cardolabs.com, once nothing is under way here.")
                }
            }
            switch swarm.role {
            case .alone, .open: EmptyView()
            case .primary:
                if app.network.isOn {
                    if let address = app.network.addresses.first { LabeledContent("Address for the other computers") { Text(verbatim: app.network.url(address) + "/v1").monospaced().textSelection(.enabled) } }
                } else {
                    LabeledContent("Agents on the other computers cannot ask this Mac yet.") { Button("Let Them Ask") { app.network.set(true) } }
                }
            case .secondary(let primary):
                Label("This Mac takes no direct request, even from its own apps. Ask \(swarm.name(of: primary)).", systemImage: "lock.fill")
                if app.server.isOpenDespiteRefusal { Text("Its model starts again behind the lock once it has no request left.").font(.callout).foregroundStyle(.secondary) }
                if hasTrouble { Label("\(swarm.name(of: primary)) does not answer. Leave the swarm to use this Mac by itself.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            }
            if swarm.role == .alone, app.network.isOn, !app.network.isSecure { Text("Once paired, this Mac encrypts all it exchanges: your other computers then need new commands, from the Server page.").font(.callout).foregroundStyle(.secondary) }
            if let shown = swarm.shown {
                LabeledContent {
                    Text(verbatim: shown.code).font(.title2.monospaced()).textSelection(.enabled)
                    Button("Cancel") { swarm.hide() }
                } label: {
                    Text("Code")
                    Text("Until \(shown.end.formatted(date: .omitted, time: .shortened)), and for one Mac.")
                }
                LabeledContent("Address of this Mac") { Text(verbatim: app.network.addresses.joined(separator: "\n")).monospaced().multilineTextAlignment(.trailing).textSelection(.enabled) }
                Text("On the other Mac, open this page, choose “Type a Code…” and give both.").font(.callout).foregroundStyle(.secondary)
            }
            if let problem = problem ?? (swarm.role == .alone ? nil : app.network.problem) { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            HStack {
                if swarm.shown == nil { Button("Show a Code", systemImage: "number") { attempt { try swarm.show() } } }
                Button("Type a Code…", systemImage: "keyboard") { isJoining = true }
                Spacer()
                if swarm.role != .alone { Button("Leave the Swarm…") { isLeaving = true } }
            }
        } header: {
            Text("Swarm")
        } footer: {
            Text("Pair your Macs that have Kanonotan: a code shown on one and typed on the other, and both know each other. What they exchange is encrypted. Add the other computers, such as a PC with LM Studio, by their address below.")
        }
        .sheet(isPresented: $isJoining) { JoinSheet() }
        .confirmationDialog("Leave the swarm?", isPresented: $isLeaving) {
            Button("Leave", role: .destructive) { attempt { try swarm.leave() } }
        } message: { Text("This Mac takes the requests of its own apps again, and the others forget it if they answer now. Its models stay.") }
    }

    private func attempt(_ work: () throws -> Void) { do { try work(); problem = nil } catch { problem = SwarmControl.words(error) } }
}

private struct JoinSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var code = ""
    @State private var problem: String?

    var body: some View {
        Form {
            Section {
                TextField("Address", text: $address, prompt: Text(verbatim: "192.168.1.20"))
                TextField("Code", text: $code, prompt: Text(verbatim: "ABCD-EFGH-JKLM-NPQR"))
            } header: {
                Text("Pair with Another Mac")
            } footer: {
                Text("The other Mac shows both, on its Computers page, after “Show a Code”.")
            }
            if app.swarm.isJoining { ProgressView().controlSize(.small) }
            if let problem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) { Button("Pair") { Task { await join() } }.disabled(app.swarm.isJoining || address.isEmpty || code.isEmpty) }
        }
    }

    private func join() async {
        do { try await app.swarm.join(address, code: code); dismiss() } catch { problem = SwarmControl.words(error) }
    }
}

/// On the page of a model: each Mac of the swarm, and one button for all of them.
struct SwarmDownload: View {
    @Environment(AppModel.self) private var app
    let model: SwarmModel

    private var swarm: SwarmControl { app.swarm }
    private var rooms: [UUID: SwarmRoom?] { swarm.rooms[model.id] ?? [:] }
    private var own: SwarmRoom { app.room(for: model) }
    private var canStart: Bool { own.canStart || swarm.peers.contains { rooms[$0.id]??.canStart == true } }

    var body: some View {
        if !swarm.peers.isEmpty, model.isSound {
            Section {
                row(Text("This Mac"), .some(own)) { app.library.cancel(model.id) }
                ForEach(swarm.peers) { peer in
                    row(Text(verbatim: peer.name), rooms[peer.id]) { Task { await swarm.cancel(model, on: peer.id) } }
                }
                Button("Download on the Whole Swarm", systemImage: "arrow.down.circle") { Task { await swarm.download(model) } }.disabled(!canStart)
            } header: {
                Text("On your swarm")
            } footer: {
                Text("Each Mac that can take the model downloads it by itself, with its own settings. For a model that asks you to accept its terms, each one needs your Hugging Face token. The token is never sent.")
            }
            .task(id: model) {
                while !Task.isCancelled {
                    await swarm.look(at: model)
                    try? await Task.sleep(for: .seconds(3))
                }
            }
        }
    }

    private func row(_ name: Text, _ room: SwarmRoom??, cancel: @escaping () -> Void) -> some View {
        LabeledContent {
            switch room {
            case nil: Text("Asking it…").foregroundStyle(.secondary)
            case .some(nil): Text("It does not answer").foregroundStyle(.orange)
            case .some(let room?):
                switch room.step {
                case .installed: PresenceLabel(isHere: true)
                case .running(let share):
                    if let share { ProgressView(value: min(max(share, 0), 1)).frame(width: 120) } else { ProgressView().controlSize(.small) }
                    Button("Cancel Download", action: cancel)
                case .waiting:
                    Text("Waiting").foregroundStyle(.secondary)
                    Button("Cancel Download", action: cancel)
                case .absent: Text(Self.words(room)).foregroundStyle(room.canStart ? Color.secondary : .orange)
                case .failed(let why): Text(verbatim: why).foregroundStyle(.red).lineLimit(3)
                }
            }
        } label: { name }
    }

    private static func words(_ room: SwarmRoom) -> LocalizedStringKey {
        guard room.hasSplash else { return "Splash is not installed there" }
        return switch room.fit {
        case .tooLarge: "Too large for its memory"
        case .unknown: "It cannot tell whether it fits"
        case .comfortable: room.hasDisk ? "It fits" : "Not enough free space on its disk"
        case .tight: room.hasDisk ? "It fits, just" : "Not enough free space on its disk"
        }
    }
}
