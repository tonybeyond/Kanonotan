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
