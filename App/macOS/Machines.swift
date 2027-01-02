import KanonotanKit
import Observation
import SwiftUI
import SystemConfiguration

/// The computers that share the requests, behind one address of this Mac.
@Observable final class Machines {
    private struct Kept: Codable {
        var nodes: [Node] = []
        /// Where this Mac comes among them.
        var herePlace = 0
        var usesHere = true
        var isHereByName: Bool?
    }

    private static let onKey = "sharesRequests", portKey = "sharedPort", ruleKey = "sharingRule"
    private let file: URL
    private let fleet = Fleet()
    private var kept: Kept
    private(set) var isOn = false
    private(set) var port = UserDefaults.standard.object(forKey: portKey) as? Int ?? 8020
    private(set) var rule = UserDefaults.standard.string(forKey: ruleKey).flatMap(Fleet.Rule.init) ?? .fastest
    private(set) var problem: String?
    /// What agents call each computer.
    private(set) var names: [String: String] = [:]
    private(set) var reports: [String: Fleet.Report] = [:]
    /// The longest one among those that answer.
    private(set) var context: Int?
    @ObservationIgnored private var relay: Relay?
    @ObservationIgnored private var watch: Task<Void, Never>?
    /// The port of the model of this Mac and what it can take; nil while none is ready.
    @ObservationIgnored var here: () -> (port: Int, health: NodeHealth)? = { nil }
    /// What the Macs use now, by their row.
    @ObservationIgnored var loads: () async -> [String: (load: MacLoad, isWorking: Bool)] = { [:] }
    @ObservationIgnored private var loadWatch: Task<Void, Never>?
    @ObservationIgnored private var tellWatch: Task<Void, Never>?
    /// The PCs whose program does not answer, and how many rounds it is left alone.
    private(set) var silent: Set<Node.ID> = []
    @ObservationIgnored private var rests: [Node.ID: Int] = [:]
    /// What the models of each PC need: when it was last told.
    @ObservationIgnored private var toldNeeds: [Node.ID: ContinuousClock.Instant] = [:]
    /// What became of the last change of a model there.
    private(set) var studioOutcomes: [Node.ID: Fleet.StudioOutcome] = [:]
    /// Called when the address opens, closes or moves.
    @ObservationIgnored var moved: () -> Void = {}
    /// The primary of a swarm shares, whatever the user chose before.
    private(set) var isPrimary = false
    /// What the apps are told on a secondary, which shares nothing.
    private var refusal: String?
    /// Whether this Mac itself shares requests now.
    var isSharing: Bool { isOn && refusal == nil }

    init(file: URL) {
        self.file = file
        kept = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Kept.self, from: $0) } ?? Kept()
        fleet.follow(rule)
    }

    enum Row: Identifiable, Hashable {
        case here, node(Node)
        var id: String { switch self { case .here: Fleet.Member.here; case .node(let node): node.id.uuidString } }
    }

    /// In the order they are used.
    var rows: [Row] {
        var rows = kept.nodes.map(Row.node)
        rows.insert(.here, at: min(max(kept.herePlace, 0), rows.count))
        return rows
    }

    var usesHere: Bool { kept.usesHere }
    /// Whether it only takes the requests that name it.
    func isByName(_ row: Row) -> Bool { switch row { case .here: kept.isHereByName == true; case .node(let node): node.isByName == true } }
    /// What passed through the shared address.
    var log: FleetLog { fleet.log }
    var address: String { "http://127.0.0.1:\(port)" }

    /// At the opening of the app.
    func resume() { if wantsIt { open() } }

    private var wantsIt: Bool { UserDefaults.standard.bool(forKey: Self.onKey) }

    func play(isPrimary: Bool, refusal: String?) {
        guard isPrimary != self.isPrimary || refusal != self.refusal else { return }
        (self.isPrimary, self.refusal) = (isPrimary, refusal)
        relay?.refuse(with: refusal)
        if refusal != nil { reports = [:] }
        // It stays so afterwards: to close would cut the answers under way.
        if isPrimary { UserDefaults.standard.set(true, forKey: Self.onKey); open() }
    }

    func set(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.onKey)
        if wantsIt { open() } else { close() }
    }

    func follow(_ new: Fleet.Rule) {
        rule = new
        UserDefaults.standard.set(new.rawValue, forKey: Self.ruleKey)
        fleet.follow(new)
    }

    static var ownName: String { SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "mac" }

    /// Those an agent can ask for alone.
    var choices: [(name: String, context: Int?)] { rows.compactMap { row in names[row.id].flatMap { name in reports[row.id]?.health.map { (name, $0.context) } } } }

    func setPort(_ new: Int) {
        let new = min(max(new, 1024), 65_535)
        guard new != port else { return }
        port = new
        UserDefaults.standard.set(new, forKey: Self.portKey)
        if isOn || problem != nil { close(); open() }
    }

    private func open() {
        guard relay == nil else { return }
        do {
            relay = try Relay(port: port, reach: .fleet(fleet), target: 0)
            relay?.refuse(with: refusal)
            (isOn, problem) = (true, nil)
            gather()
            moved()
            watch = Task { [weak self] in
                // Often for what runs, rarely for what asks the network.
                for count in 0... {
                    guard let self, !Task.isCancelled else { return }
                    if refusal == nil {
                        if count % 8 == 0 { await fleet.refresh() }
                        update()
                    }
                    try? await Task.sleep(for: .seconds(2))
                }
            }
            loadWatch = Task { [weak self] in
                while let self, !Task.isCancelled {
                    if refusal == nil {
                        let all = await loads()
                        guard !Task.isCancelled else { return }
                        for row in rows {
                            if case .node(let node) = row, tells(node) { continue }
                            fleet.learn(row.id, load: all[row.id]?.load, isWorking: all[row.id]?.isWorking ?? false)
                        }
                        update()
                    }
                    try? await Task.sleep(for: .seconds(fleet.wantsLoadSoon ? 3 : 6))
                }
            }
            // Apart: a PC that is stuck takes seconds to fail, and the Macs do not wait for it.
            tellWatch = Task { [weak self] in
                while let self, !Task.isCancelled {
                    if refusal == nil {
                        await tell()
                        guard !Task.isCancelled else { return }
                        update()
                    }
                    try? await Task.sleep(for: .seconds(fleet.wantsLoadSoon ? 3 : 6))
                }
            }
        } catch { problem = String(localized: "The port \(port) is in use. Choose another one.") }
    }

    /// At once, after a change on another Mac.
    func refresh() async {
        guard isSharing else { return }
        await fleet.refresh()
        update()
    }

    /// A PC that tells its load with the small program.
    private func tells(_ node: Node) -> Bool { node.tellsLoad == true && node.isOn }

    /// Reads the loads of the PCs, each counted as soon as it comes. One whose program is off is asked less often.
    private func tell() async {
        let tellers = kept.nodes.filter(tells), open = tellers.filter { reports[$0.id.uuidString]?.health != nil }, ids = Set(open.map(\.id))
        if !silent.isSubset(of: ids) { silent.formIntersection(ids) }
        rests = rests.filter { ids.contains($0.key) }
        for node in tellers where !ids.contains(node.id) { fleet.learn(node.id.uuidString, load: nil) }
        let asked = open.filter { node in
            rests[node.id, default: 0] -= 1
            return rests[node.id, default: 0] < 0
        }
        await withTaskGroup(of: (Node.ID, MacLoad?).self) { group in
            for node in asked { group.addTask { (node.id, await node.load()) } }
            for await (id, load) in group {
                // Sharing may have stopped meanwhile, or the PC have changed.
                guard !Task.isCancelled, kept.nodes.contains(where: { $0.id == id && tells($0) }) else { continue }
                rests[id] = load == nil ? 5 : 0
                if silent.contains(id) != (load == nil) { silent.formSymmetricDifference([id]) }
                fleet.learn(id.uuidString, load: load)
            }
        }
        // It takes the program a while to ask LM Studio; afterwards little changes.
        for node in open where !silent.contains(node.id) && reports[node.id.uuidString]?.studio != nil && toldNeeds[node.id].map({ .now - $0 > .seconds(600) }) ?? true {
            guard let needs = await node.needs(), !Task.isCancelled else { continue }
            toldNeeds[node.id] = .now
            fleet.learn(node.id.uuidString, needs: needs)
        }
    }

    /// Has LM Studio load a model there, in the place of the one that runs. A nil context is the one that suits the model.
    func load(_ model: StudioShelf.Model, context: Int?, on node: Node, evenIfWorking: Bool = false) async {
        guard isSharing, var new = kept.nodes.first(where: { $0.id == node.id }), let report = reports[node.id.uuidString] else { return }
        if !evenIfWorking, report.running > 0 { studioOutcomes[node.id] = .working; return }
        studioOutcomes[node.id] = nil
        // From now on its requests are for this model, which is loaded again with this context when it must.
        new.model = model.key
        new.contexts = new.contexts ?? [:]
        new.contexts?[model.key] = context
        if new.contexts?.isEmpty == true { new.contexts = nil }
        if new != node { do { try save(new, key: nil, checks: false) } catch { studioOutcomes[node.id] = .refused; return } }
        let id = node.id.uuidString
        let change = Task { await fleet.load(model.key, context: context ?? StudioShelf.suited(to: model, report.needs), on: id, evenIfWorking: evenIfWorking) }
        // The row tells of it at once.
        try? await Task.sleep(for: .milliseconds(200))
        update()
        let outcome = await change.value
        if kept.nodes.contains(where: { $0.id == node.id }) { studioOutcomes[node.id] = outcome }
        await fleet.refresh()
        update()
    }

    private func close() {
        watch?.cancel()
        loadWatch?.cancel()
        tellWatch?.cancel()
        relay?.stop()
        (relay, watch, isOn, problem, reports, context) = (nil, nil, false, nil, [:], nil)
        (loadWatch, tellWatch, silent, rests) = (nil, nil, [], [:])
        moved()
    }

    /// Tells the fleet who belongs to it.
    private func gather() {
        fleet.name(rows.map { row in
            switch row {
            case .here: (row.id, Self.ownName)
            case .node(let node): (row.id, node.name)
            }
        })
        names = fleet.names
        fleet.reserve(Set(rows.filter(isByName).map(\.id)))
        fleet.set(rows.compactMap { row in
            switch row {
            case .here: kept.usesHere ? Fleet.Member(port: here()?.port ?? 0) : nil
            case .node(let node): node.isOn ? Fleet.Member(node, key: try? Self.store(node.id).token()) : nil
            }
        })
        update()
    }

    private func update() {
        guard isSharing else { return }
        fleet.setHere(here()?.health)
        // Only what changed: each change has the views computed again.
        if case let new = fleet.reports, new != reports { reports = new }
        if case let new = fleet.context, new != context { context = new }
    }

    /// The model of this Mac started, stopped or moved.
    func hereChanged() { if isOn { gather() } }

    /// Asks one again at once, after a change.
    func check() async {
        guard isOn, refusal == nil else { return }
        await fleet.refresh()
        update()
    }

    // MARK: The list

    private static func store(_ id: Node.ID) -> TokenStore { TokenStore(service: "Kanonotan", account: "computer \(id.uuidString)") }

    /// Without its key, which stays in the keychain. Nil where the keychain has none.
    func hasKey(_ node: Node) -> Bool { (try? Self.store(node.id).token()) != nil }

    /// The Macs of the swarm, among the others.
    var paired: [Node] { kept.nodes.filter { $0.isPaired == true } }
    func secret(of node: UUID) -> String? { try? Self.store(node).token() }

    /// What the user set for it stays. One whose address was typed gives its place to the same one, paired.
    func keepPaired(_ node: Node, secret: String?) throws {
        if let secret { try Self.store(node.id).save(secret) }
        var new = kept, node = node
        if let place = new.nodes.firstIndex(where: { $0.id == node.id }) {
            (node.isOn, node.isByName, node.model) = (new.nodes[place].isOn, new.nodes[place].isByName, new.nodes[place].model)
            guard new.nodes[place] != node || secret != nil else { return }
            new.nodes[place] = node
        } else {
            let places = Set([node.host] + (node.others ?? []))
            let same = new.nodes.indices.filter { new.nodes[$0].isPaired != true && new.nodes[$0].port == node.port && places.contains(new.nodes[$0].host) }
            if let first = same.first {
                (node.isOn, node.isByName) = (new.nodes[first].isOn, new.nodes[first].isByName)
                let olds = same.map { new.nodes[$0].id }
                new.nodes[first] = node
                for old in olds.dropFirst() {
                    guard let place = new.nodes.firstIndex(where: { $0.id == old }) else { continue }
                    new.nodes.remove(at: place)
                    if place < new.herePlace { new.herePlace -= 1 }
                }
                for old in olds { try? Self.store(old).save(nil) }
            } else { new.nodes.append(node) }
        }
        try keep(new)
        Task { await check() }
    }

    /// The secret of one that is no longer in the list opens nothing, even if the keychain keeps it.
    func forgetPaired(_ id: UUID) throws {
        guard let node = kept.nodes.first(where: { $0.id == id }) else { return }
        do { try remove(node) } catch is TokenStore.Failure {}
    }

    /// A nil key leaves the one that is kept; an empty one removes it.
    func save(_ node: Node, key: String?, checks: Bool = true) throws {
        if let key { try Self.store(node.id).save(key) }
        var new = kept
        if let place = new.nodes.firstIndex(where: { $0.id == node.id }) { new.nodes[place] = node } else {
            new.nodes.append(node)
        }
        try keep(new)
        if checks { Task { await check() } }
    }

    func remove(_ node: Node) throws {
        var new = kept
        guard let place = new.nodes.firstIndex(where: { $0.id == node.id }) else { return }
        new.nodes.remove(at: place)
        if place < new.herePlace { new.herePlace -= 1 }
        try keep(new)
        try Self.store(node.id).save(nil)
    }

    func use(_ row: Row, _ on: Bool) throws {
        var new = kept
        switch row {
        case .here: new.usesHere = on
        case .node(let node): if let place = new.nodes.firstIndex(where: { $0.id == node.id }) { new.nodes[place].isOn = on }
        }
        try keep(new)
        if on { Task { await check() } }
    }

    /// Nobody is left for a request without a name.
    var allByName: Bool {
        let used = rows.filter { switch $0 { case .here: kept.usesHere; case .node(let node): node.isOn } }
        return !used.isEmpty && used.allSatisfy(isByName)
    }

    func reserve(_ row: Row, _ on: Bool) throws {
        var new = kept
        switch row {
        case .here: new.isHereByName = on ? true : nil
        case .node(let node): if let place = new.nodes.firstIndex(where: { $0.id == node.id }) { new.nodes[place].isByName = on ? true : nil }
        }
        try keep(new)
    }

    func move(_ from: IndexSet, to: Int) throws {
        var all = rows
        all.move(fromOffsets: from, toOffset: to)
        var new = kept
        new.nodes = all.compactMap { if case .node(let node) = $0 { node } else { nil } }
        new.herePlace = all.firstIndex(of: .here) ?? 0
        try keep(new)
    }

    /// One place up or down.
    func canShift(_ id: Row.ID, by step: Int) -> Bool { rows.firstIndex { $0.id == id }.map { rows.indices.contains($0 + step) } ?? false }

    func shift(_ id: Row.ID, by step: Int) throws {
        guard canShift(id, by: step), let place = rows.firstIndex(where: { $0.id == id }) else { return }
        try move([place], to: step > 0 ? place + 2 : place - 1)
    }

    private func keep(_ new: Kept) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(new).write(to: file, options: .atomic)
        kept = new
        if isOn { gather() }
    }
}

struct MachinesView: View {
    @Environment(AppModel.self) private var app
    @State private var port = 0
    @State private var edited: Edited?
    @State private var removed: Node?
    @State private var chosen: Machines.Row.ID?
    @State private var problem: String?
    @State private var isSettingUp = false

    private struct Edited: Identifiable {
        let node: Node?
        let id = UUID()
    }

    private var machines: Machines { app.machines }

    var body: some View {
        Form {
            SwarmSection()
            if !isSecondary { sharing }
            computers
        }
        .formStyle(.grouped)
        .navigationTitle("Computers")
        .onAppear { port = machines.port }
        .sheet(item: $edited) { MachineEditor(node: $0.node) }
        .sheet(isPresented: $isSettingUp) { SetupSheet() }
        .confirmationDialog("Remove this computer?", isPresented: Binding { removed != nil } set: { if !$0 { removed = nil } }, presenting: removed) { node in
            Button("Remove", role: .destructive) { attempt { if node.isPaired == true { try app.swarm.remove(node.id) } else { try machines.remove(node) } } }
        } message: { node in
            if node.isPaired == true { Text("\(node.name) leaves the swarm, and all its Macs forget it. Its models stay there.") } else { Text("\(node.name) gets no more requests, and its key leaves the keychain.") }
        }
    }

    private var isSecondary: Bool { if case .secondary = app.swarm.role { true } else { false } }

    @ViewBuilder private var sharing: some View {
        Section {
            Toggle(isOn: Binding { machines.isOn } set: { machines.set($0) }) {
                Text("Share the requests between your computers")
                Text("Your agents keep one address. Each request goes to the computer that should answer it first.")
            }
            .disabled(machines.isPrimary)
            .help(machines.isPrimary ? "The primary of a swarm always shares them." : "")
            if let problem = machines.problem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            if machines.isOn || machines.problem != nil {
                TextField("Port", value: $port, format: .number.grouping(.never)).onSubmit { machines.setPort(port); port = machines.port }
            }
            if machines.isOn {
                let full = machines.address + "/v1"
                LabeledContent {
                    Text(verbatim: full).monospaced().textSelection(.enabled)
                    CopyButton(title: "Copy", text: full)
                } label: {
                    Text("Address")
                    Text("For Claude Code and apps made for Claude, without /v1.")
                }
                LabeledContent {
                    Text(verbatim: ServeSettings.clientName).monospaced().textSelection(.enabled)
                } label: {
                    Text("Model name")
                    Text("Kanonotan then chooses the computer.")
                }
                LabeledContent {
                    if let context = machines.context {
                        ForEach([Agent.claude, .opencode, .codex]) { agent in
                            if let command = agent.directCommand(port: machines.port, context: context, others: machines.choices) { CopyButton(title: "\(agent.title)", text: command) }
                        }
                    } else { Text("Once a computer answers").foregroundStyle(.secondary) }
                } label: {
                    Text("Copy a command")
                    Text("Paste it in a terminal of this Mac, in the folder of your project.")
                }
            }
        } footer: {
            Text("The apps of this Mac need no key. The address of the Server page stays as it is, for this Mac alone.")
        }
        if machines.isOn {
            Section {
                Picker("New conversations go to", selection: Binding { machines.rule } set: { machines.follow($0) }) {
                    Text("The one that should answer first").tag(Fleet.Rule.fastest)
                    Text("The first of the list that is free").tag(Fleet.Rule.order)
                    Text("Each computer in turn").tag(Fleet.Rule.turns)
                }
            } header: {
                Text("How they are shared")
            } footer: {
                switch machines.rule {
                case .fastest: Text("Kanonotan compares the speed of each computer, what waits there and what it has read already. Where two are about as fast, the first of the list is preferred. A conversation may move to another computer.")
                case .order: Text("The next one only gets work once the one before is full. A conversation stays on its computer, unless it is full and one higher in the list is free.")
                case .turns: Text("Slow computers get as many conversations as quick ones, and the whole is then often slower. A conversation stays on its computer, as with the order of the list.")
                }
            }
        }
    }

    private var computers: some View {
        Section {
            List(selection: $chosen) {
                ForEach(machines.rows) { row in
                    MachineRow(row: row, edit: { edited = Edited(node: $0) }, remove: { removed = $0 }, use: { on in attempt { try machines.use(row, on) } }, reserve: { on in attempt { try machines.reserve(row, on) } })
                        .contextMenu { shifts(row.id) }
                        .accessibilityActions { shifts(row.id) }
                }
                .onMove { from, to in attempt { try machines.move(from, to: to) } }
            }
            HStack {
                Button("Add a Computer…", systemImage: "plus") { edited = Edited(node: nil) }
                if app.swarm.role != .alone, !isSecondary { Button("Suggest a Setup…", systemImage: "wand.and.stars") { isSettingUp = true } }
                Spacer()
                shifts(chosen, hasKeys: true).labelStyle(.iconOnly)
            }
            if machines.isSharing, machines.allByName { Label("All are kept for the agents that name them: a request that names none gets an error.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            if let problem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
        } header: {
            Text("Computers")
        } footer: {
            Text("An agent that asks for the name of a computer, such as kanonotan/office-pc, as its model always gets that one, and an error if it does not answer. To change their order, drag the computers, or select one and press ⌥⌘↑ or ⌥⌘↓. A model is never split, and they may run different ones: turn off one whose model does not suit you, or keep it for the agents that name it.")
        }
    }

    /// For those who do not drag.
    @ViewBuilder private func shifts(_ id: Machines.Row.ID?, hasKeys: Bool = false) -> some View {
        Button("Move Up", systemImage: "arrow.up") { shift(id, by: -1) }.disabled(!canShift(id, by: -1)).help("Move Up")
            .keyboardShortcut(hasKeys ? KeyboardShortcut(.upArrow, modifiers: [.option, .command]) : nil)
        Button("Move Down", systemImage: "arrow.down") { shift(id, by: 1) }.disabled(!canShift(id, by: 1)).help("Move Down")
            .keyboardShortcut(hasKeys ? KeyboardShortcut(.downArrow, modifiers: [.option, .command]) : nil)
    }

    private func canShift(_ id: Machines.Row.ID?, by step: Int) -> Bool { id.map { machines.canShift($0, by: step) } ?? false }
    private func shift(_ id: Machines.Row.ID?, by step: Int) { if let id { attempt { try machines.shift(id, by: step) } } }

    private func attempt(_ work: () throws -> Void) {
        do { try work(); problem = nil } catch { problem = error is TokenStore.Failure ? String(localized: "The keychain refused the key.") : error.localizedDescription }
    }
}

private struct MachineRow: View {
    @Environment(AppModel.self) private var app
    let row: Machines.Row
    let edit: (Node) -> Void
    let remove: (Node) -> Void
    let use: (Bool) -> Void
    let reserve: (Bool) -> Void

    private var isUsed: Bool { switch row { case .here: app.machines.usesHere; case .node(let node): node.isOn } }
    private var report: Fleet.Report? { app.machines.reports[row.id] }
    /// Its name in the swarm. A PC has none: it cannot be the primary.
    private var member: UUID? {
        guard app.swarm.role != .alone else { return nil }
        return switch row { case .here: app.swarm.id; case .node(let node): node.isPaired == true ? node.id : nil }
    }

    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(color).frame(width: 8, height: 8).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                switch row {
                case .here: Text("This Mac")
                case .node(let node): Text(verbatim: node.name)
                }
                Text(state).font(.callout).foregroundStyle(.secondary)
                if isUsed, app.machines.isSharing, let name = app.machines.names[row.id] { Text(verbatim: name).font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled) }
                if isUsed, app.machines.isSharing, let report, report.health != nil {
                    if let pace = report.pace {
                        Text("Reads \(Self.speed(pace.read)) tokens/s, writes \(Self.speed(pace.write))").font(.callout).monospacedDigit().foregroundStyle(.secondary)
                    } else if report.isMeasuring { Text("Measuring its speed…").font(.callout).foregroundStyle(.secondary) }
                    else if report.isUnmeasured, !app.machines.isByName(row) { Text("Speed unknown: used after the others").font(.callout).foregroundStyle(.secondary) }
                }
                if isUsed, app.machines.isSharing, let load = report?.load {
                    Text(Self.words(load)).font(.callout).monospacedDigit().foregroundStyle(load.pressure == .normal ? AnyShapeStyle(.secondary) : AnyShapeStyle(load.pressure.color))
                    if report?.isStrained == true { Label("Busy with something else: the others are asked first", systemImage: "gauge.with.dots.needle.100percent").font(.callout).foregroundStyle(.orange) }
                }
                if isUsed, app.machines.isSharing, case .node(let node) = row, node.tellsLoad == true, app.machines.silent.contains(node.id), report?.health != nil {
                    Text("Its load is unknown: kanonotan-load does not answer").font(.callout).foregroundStyle(.secondary)
                }
                if let report, report.served + report.missed + report.running > 0 {
                    Text("\(report.running) running · \(report.served) answered · \(report.missed) left to another").font(.callout).monospacedDigit().foregroundStyle(.secondary)
                }
                if case .node(let node) = row, node.isPaired == true { ShelfControls(peer: node, isTold: isUsed && report?.health != nil).padding(.top, 2) }
                if case .node(let node) = row, node.isPaired != true, isUsed, app.machines.isSharing, let report, report.studio != nil || report.isLoading { StudioControls(node: node, report: report).padding(.top, 2) }
                if isUsed, app.machines.isSharing {
                    Toggle("Only when an agent names it", isOn: Binding { app.machines.isByName(row) } set: { reserve($0) }).toggleStyle(.checkbox).controlSize(.small)
                        .help("It then gets no other request, even when the others are busy or do not answer.")
                }
            }
            Spacer()
            if let member {
                if app.swarm.order.primary == member {
                    Label("Primary", systemImage: "star.fill").font(.callout).foregroundStyle(.secondary).help("Your agents ask this one. It shares the requests with the others.")
                } else {
                    Button("Make Primary") { app.swarm.choose(member) }
                        .help("Your agents then ask this Mac only. The other Macs of the swarm refuse direct requests, and take those it gives them.")
                }
            }
            if case .node(let node) = row {
                if node.isPaired != true { Button("Edit…") { edit(node) } }
                Button("Remove…") { remove(node) }
            }
            if case .node(let node) = row, node.isPaired == true { Image(systemName: "link").foregroundStyle(.secondary).help("Paired with this Mac") }
            Toggle("Use it", isOn: Binding { isUsed } set: { use($0) }).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
        .padding(.vertical, 2)
    }

    private static func words(_ load: MacLoad) -> String {
        func share(_ value: Double) -> String { value.formatted(.percent.precision(.fractionLength(0))) }
        return [String(localized: "\(load.available.formatted(.byteCount(style: .memory))) free of \(load.memory.formatted(.byteCount(style: .memory)))"),
                load.processor.map { String(localized: "processor \(share($0))") }, load.graphics.map { String(localized: "graphics \(share($0))") }].compactMap(\.self).joined(separator: " · ")
    }

    private static func speed(_ seconds: Double) -> String { (1 / max(seconds, 0.000_01)).formatted(.number.precision(.significantDigits(2))) }

    private var color: Color {
        if case .node(let node) = row, node.isPaired == true, app.swarm.troubles[node.id] != nil { return .orange }
        guard app.machines.isSharing, isUsed else { return .secondary }
        if report?.health != nil { return .green }
        return report?.problem == nil || report?.problem == .noModel ? .secondary : .orange
    }

    private var state: String {
        if case .node(let node) = row, node.isPaired == true {
            if app.swarm.troubles[node.id] == .stranger { return String(localized: "It no longer knows this Mac: remove it, then pair again") }
            if app.swarm.troubles[node.id] == .unreachable { return String(localized: "It does not answer") }
        }
        guard isUsed else { return String(localized: "Not used") }
        guard app.machines.isSharing else { if case .node(let node) = row { return "\(node.host):\(node.port)" } else { return String(localized: "Its running model") } }
        if let health = report?.health {
            // Served by llama.cpp, it goes by the name that all of them answer to.
            var told: String?
            if case .node(let node) = row, node.isPaired == true { told = app.swarm.shelves[node.id]??.title }
            let name = health.title ?? told ?? health.model
            let context = health.context.map { String(localized: "\($0.formatted()) tokens of context") }
            return [name, context, String(localized: "\(health.slots) at once")].compactMap(\.self).joined(separator: " · ")
        }
        if report?.isLoading == true { return String(localized: "LM Studio loads a model there…") }
        return switch report?.problem {
        case .unreachable: String(localized: "It does not answer")
        case .refusedKey: String(localized: "It refuses the key")
        case .noModel: String(localized: "No model runs there")
        case nil: String(localized: "Asking it…")
        }
    }
}

private struct MachineEditor: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let node: Node?
    @State private var name = ""
    @State private var address = ""
    @State private var key = ""
    @State private var certificate = ""
    @State private var model = ""
    @State private var hadKey = false
    @State private var tellsLoad = false
    @State private var problem: String?

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $name, prompt: Text("My PC"))
                TextField("Address", text: $address, prompt: Text(verbatim: "100.90.1.2:1234"))
                SecureField("Key", text: $key, prompt: hadKey && !isElsewhere ? Text("Unchanged") : Text("If it wants one"))
                TextField("Model", text: $model, prompt: Text("The one that is loaded"))
                TextField("Certificate", text: $certificate, prompt: Text("For a Kanonotan that encrypts"), axis: .vertical).lineLimit(1...3)
            } header: {
                Text(node == nil ? "Add a Computer" : "Edit the Computer")
            } footer: {
                Text("Another Mac with Kanonotan: copy the address, the key and the certificate from its Server page. A PC: the address of LM Studio, or of another server with the API of OpenAI, opened to this Mac. Without a certificate nothing is encrypted, unless your network does it, as NetBird and Tailscale do.")
            }
            if certificate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Section {
                    Toggle(isOn: $tellsLoad) {
                        Text("Count what this PC uses")
                        Text("Experimental. Busy with something else, a game for example, it is then asked after the others.")
                    }
                    if tellsLoad { LabeledContent("For Windows, to start on the PC") { Button("Save kanonotan-load…") { saveProgram() } } }
                } footer: {
                    if tellsLoad { Text("This small program tells your private networks, without a key, the memory, the processor and the graphics that the PC uses, what each model of LM Studio needs, and nothing else. Open it with Notepad: its first lines tell how to start it.") }
                }
            }
            if let problem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) { Button(node == nil ? "Add" : "Save") { save() }.disabled(address.trimmingCharacters(in: .whitespaces).isEmpty) }
        }
        .onAppear {
            guard let node else { return }
            (name, address, certificate, model) = (node.name, "\(node.host):\(node.port)", node.certificate ?? "", node.model ?? "")
            hadKey = app.machines.hasKey(node)
            tellsLoad = node.tellsLoad == true
        }
    }

    /// The key it had belongs to the computer at the former address.
    private var isElsewhere: Bool {
        guard let node, let place = Node.place(in: address) else { return false }
        return place.host != node.host || place.port != node.port
    }

    private func saveProgram() {
        guard let program = Bundle.main.url(forResource: "kanonotan-load", withExtension: "ps1") else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = program.lastPathComponent
        guard panel.runModal() == .OK, let place = panel.url else { return }
        do { try Data(contentsOf: program).write(to: place, options: .atomic); problem = nil } catch { problem = error.localizedDescription }
    }

    private func save() {
        func clean(_ text: String) -> String? { let text = text.trimmingCharacters(in: .whitespacesAndNewlines); return text.isEmpty ? nil : text }
        guard let place = Node.place(in: address) else { problem = String(localized: "This address is not one."); return }
        let authority = clean(certificate)
        if let authority { guard Node.isCertificate(authority) else { problem = String(localized: "This certificate cannot be read. Copy it again from the other Mac."); return } }
        if place.isSecure, authority == nil { problem = String(localized: "An https address needs the certificate of the other Mac."); return }
        var new = node ?? Node(name: "", host: "", port: 0)
        (new.name, new.host, new.port) = (clean(name) ?? place.host, place.host, place.port ?? (authority == nil ? 1234 : 8010))
        (new.certificate, new.model) = (authority, clean(model))
        // Another computer has other models.
        if isElsewhere { new.contexts = nil }
        new.tellsLoad = tellsLoad && authority == nil ? true : nil
        do {
            try app.machines.save(new, key: clean(key) ?? (isElsewhere ? "" : nil))
            dismiss()
        } catch { problem = error is TokenStore.Failure ? String(localized: "The keychain refused the key.") : error.localizedDescription }
    }
}
