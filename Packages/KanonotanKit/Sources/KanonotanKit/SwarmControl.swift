import Foundation
import Observation

/// What the swarm needs of the app around it.
@MainActor public protocol SwarmHouse: AnyObject {
    /// The Macs paired with this one.
    var peers: [Node] { get }
    func secret(of peer: UUID) -> String?
    /// Takes the place of one with the same id, and of the same Mac where its address was typed.
    func keep(_ peer: Node, secret: String?) throws
    func forget(_ peer: UUID) throws
    /// Opens this Mac to those the gate knows, always encrypted. Nil closes it, but for the guests of the user.
    func open(to gate: SwarmGate?)
    /// The name, the addresses, the port and the certificate of this Mac; nil while it has none.
    func own(_ id: UUID) -> SwarmPeer?
    /// Applies what the role changes here. `refusal` is for the apps of a secondary.
    func play(_ role: SwarmControl.Role, refusal: String?)
    func room(for model: SwarmModel) -> SwarmRoom
    func download(_ model: SwarmModel)
    func cancel(_ model: String)
    /// What this Mac uses now, and whether its model works.
    func currentLoad() -> (load: MacLoad, isWorking: Bool)
    func requests() -> RequestDigest
    func shelf() -> SwarmShelf
    /// Starts one of the models of the shelf, in place of the one that runs. Nil once it is under way.
    func start(shelved key: String, engine: Engine?, context: Int?, evenIfWorking: Bool) -> SwarmObstacle?
    func stop(evenIfWorking: Bool) -> SwarmObstacle?
    /// Installs the latest version of the app here, where the user allowed it. Nil once it is under way.
    func update() -> SwarmObstacle?
}

/// The swarm as this Mac sees it: who belongs to it, which one is asked, and what each can download.
@MainActor @Observable public final class SwarmControl {
    public enum Role: Hashable, Sendable {
        case alone
        /// Each Mac may be asked.
        case open
        case primary
        case secondary(UUID)
    }

    public enum Trouble: Hashable, Sendable { case unreachable, stranger }

    public enum Failure: Error, Hashable, Sendable {
        /// The network of this Mac could not be opened.
        case closed
        case notACode
        case notAnAddress
        case itself
        case pairing(Pairing.Failure)
    }

    /// An introduction that one of the two has not got yet.
    private struct Owed: Codable, Hashable { let one: UUID, other: UUID }

    /// One that another Mac has not been told to forget yet.
    private struct Gone: Codable, Hashable { let one: UUID, told: UUID }

    private struct Kept: Codable {
        var id = UUID()
        var order = SwarmOrder()
        var owed: [Owed]?
        var gone: [Gone]?
    }

    private var kept: Kept
    private let file: URL
    @ObservationIgnored private weak var house: (any SwarmHouse)?
    @ObservationIgnored public private(set) var gate: SwarmGate!
    /// The code this Mac shows, until when.
    public private(set) var shown: (code: String, end: Date)?
    /// Counted, as observers of the house do not see its peers change through it.
    public private(set) var peers: [Node] = []
    public private(set) var role = Role.alone
    public private(set) var troubles: [UUID: Trouble] = [:]
    public private(set) var isJoining = false
    /// By model, then by Mac. Nil for one that did not answer.
    public private(set) var rooms: [String: [UUID: SwarmRoom?]] = [:]
    /// By Mac, for those that answer. Nil for one that does not know of it, before 0.19.
    public private(set) var shelves: [UUID: SwarmShelf?] = [:]
    /// The number of the last question about it, by Mac.
    @ObservationIgnored private var turns: [UUID: Int] = [:]
    @ObservationIgnored private var host: Pairing.Host?
    @ObservationIgnored private var hosting: Task<Void, Never>?
    @ObservationIgnored private var watch: Task<Void, Never>?
    @ObservationIgnored private let pairingPort: Int
    /// Where the other Mac finds the code of this one.
    public var door: Int { pairingPort }
    @ObservationIgnored private var told: SwarmPeer?
    @ObservationIgnored private var isSyncing = false
    /// Something changed while the others were asked.
    @ObservationIgnored private var syncsAgain = false
    /// The keychain did not answer for all of them.
    @ObservationIgnored private var lacksSecrets = false

    public init(file: URL, pairingPort: Int = Pairing.port) {
        (self.file, self.pairingPort) = (file, pairingPort)
        let data = try? Data(contentsOf: file)
        kept = data.flatMap { try? JSONDecoder().decode(Kept.self, from: $0) } ?? Kept()
        // The others know this Mac by it, from the first meeting on.
        defer { if data == nil { write() } }
        gate = SwarmGate { [weak self] in await self?.answer($0, $1) ?? .refused("closing") }
    }

    public var id: UUID { kept.id }
    public var order: SwarmOrder { kept.order }

    /// At the opening of the app, before any model starts.
    public func begin(in house: any SwarmHouse) {
        self.house = house
        if peersChanged() { follow() }
    }

    // MARK: Who belongs to it

    /// Returns whether there is a swarm.
    @discardableResult private func peersChanged() -> Bool {
        guard let house else { return false }
        peers = house.peers
        troubles = troubles.filter { one in peers.contains { $0.id == one.key } }
        shelves = shelves.filter { one in peers.contains { $0.id == one.key } }
        let secrets = Dictionary(uniqueKeysWithValues: peers.compactMap { peer in house.secret(of: peer.id).map { (peer.id, $0) } })
        gate.set(secrets)
        lacksSecrets = secrets.count < peers.count
        if let primary = order.primary, primary != id, !peers.contains(where: { $0.id == primary }) { kept.order.primary = nil; write() }
        if peers.isEmpty, kept.order != SwarmOrder() || kept.owed != nil || kept.gone != nil { (kept.order, kept.owed, kept.gone) = (SwarmOrder(), nil, nil); write() }
        apply()
        return !peers.isEmpty
    }

    private func apply() {
        guard let house else { return }
        role = if peers.isEmpty { .alone } else if let primary = order.primary { primary == id ? .primary : .secondary(primary) } else { .open }
        var refusal: String?
        if case .secondary(let primary) = role, let peer = peers.first(where: { $0.id == primary }) {
            refusal = "this Mac is a secondary of a swarm and takes no direct request: ask its primary, \(peer.name), at https://\(peer.host):\(peer.port)/v1"
            gate.only(primary, refusal: refusal)
        } else { gate.only(nil, refusal: nil) }
        // Not before there is another Mac: what the guests of the user do must not change for a code.
        house.open(to: peers.isEmpty ? nil : gate)
        house.play(role, refusal: refusal)
    }

    private func write() {
        // Lost, the others tell the order again.
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(kept).write(to: file, options: .atomic)
    }

    /// Shows a code, which lasts ten minutes and serves once.
    public func show() throws {
        hide()
        guard house?.own(id) != nil else { throw Failure.closed }
        let new = try Pairing.Host(port: pairingPort) { [weak self] peer, others, secret, address in await self?.accept(peer, others, secret, from: address) ?? .failure(.refused("")) }
        host = new
        shown = (new.code, .now + 600)
        hosting = Task { [weak self] in
            try? await Task.sleep(for: .seconds(600))
            if !Task.isCancelled { self?.hide() }
        }
    }

    public func hide() {
        guard let old = host else { return }
        (host, shown) = (nil, nil)
        hosting?.cancel()
        old.stop()
    }

    private func accept(_ peer: SwarmPeer, _ others: [UUID], _ secret: String, from address: String) -> Result<SwarmPeer, Pairing.Failure> {
        // The Mac may have slept longer than the code lasts.
        guard let shown, shown.end > .now else { return .failure(.wrongCode) }
        guard peer.id != id else { return .failure(.refused(Pairing.isItself)) }
        let before = peers, known = Set(before.map(\.id))
        // All of two swarms would have to meet, and each has its own order.
        guard known.isEmpty || others.isEmpty || known.contains(peer.id) || others.contains(id) || !known.isDisjoint(with: others) else { return .failure(.refused(Pairing.hasOthers)) }
        guard let own = house?.own(id) else { return .failure(.refused("its network access is closed")) }
        do { try add(peer, secret, at: address) } catch { return .failure(.refused("its keychain refused the secret")) }
        owe(peer.id, before)
        // Its answer has to leave first.
        Task { try? await Task.sleep(for: .seconds(2)); hide(); await sync() }
        return .success(own)
    }

    /// Joins the Mac that shows `code`, at this address.
    public func join(_ address: String, code: String) async throws {
        guard !isJoining else { return }
        guard let code = Pairing.code(in: code) else { throw Failure.notACode }
        guard let place = Node.place(in: address) else { throw Failure.notAnAddress }
        isJoining = true
        defer { isJoining = false }
        guard let own = house?.own(id) else { throw Failure.closed }
        let before = peers, peer: SwarmPeer, secret: String
        do { (peer, secret) = try await Pairing.join(place.host, port: place.port ?? pairingPort, code: code, as: own, with: before.map(\.id)) } catch let failure as Pairing.Failure { throw Failure.pairing(failure) }
        guard peer.id != id else { throw Failure.itself }
        try add(peer, secret, at: place.host)
        owe(peer.id, before)
        Task { await sync() }
    }

    private func add(_ peer: SwarmPeer, _ secret: String, at address: String?) throws {
        var node = peers.first { $0.id == peer.id } ?? Node(name: peer.name, host: address ?? peer.addresses.first ?? "", port: peer.port)
        if let address { node.host = address }
        (node.id, node.name, node.port, node.certificate, node.others, node.isPaired) = (peer.id, peer.name, peer.port, peer.certificate, peer.addresses, true)
        try house?.keep(node, secret: secret)
        troubles[peer.id] = nil
        if kept.gone?.contains(where: { $0.one == peer.id }) == true { kept.gone?.removeAll { $0.one == peer.id }; write() }
        peersChanged()
        follow()
    }

    private func owe(_ new: UUID, _ others: [Node]) {
        let more = others.filter { $0.id != new }.map { Owed(one: $0.id, other: new) }
        guard !more.isEmpty else { return }
        kept.owed = Array(Set((kept.owed ?? []) + more))
        write()
    }

    /// Takes a Mac out of the swarm, for all of them.
    public func remove(_ peer: UUID) throws {
        let all = reachable(peers)
        try drop(peer)
        // The others hear it with the order, even if they are away now; that one may be away for good.
        if !peers.isEmpty {
            kept.gone = (kept.gone ?? []) + peers.map { Gone(one: peer, told: $0.id) }
            write()
        }
        if let it = all.first(where: { $0.0.id == peer }) { Task { _ = try? await Swarm.send(.removed(peer), to: it.0, secret: it.1, seconds: 6) } }
        Task { await sync() }
    }

    /// This Mac takes requests by itself again, whether the others answer or not.
    public func leave() throws {
        let all = reachable(peers)
        try dropAll()
        for one in all { Task { [id] in _ = try? await Swarm.send(.removed(id), to: one.0, secret: one.1, seconds: 6) } }
    }

    private func drop(_ peer: UUID) throws {
        defer { peersChanged() }
        try house?.forget(peer)
        kept.owed?.removeAll { $0.one == peer || $0.other == peer }
        kept.gone?.removeAll { $0.told == peer }
        if order.primary == peer { kept.order = SwarmOrder(primary: nil, turn: order.turn + 1) }
        write()
    }

    private func dropAll() throws {
        defer { peersChanged() }
        var failure: (any Error)?
        for peer in peers { do { try house?.forget(peer.id) } catch { failure = error } }
        if let failure { throw failure }
    }

    private func reachable(_ all: [Node]) -> [(Node, String)] { all.compactMap { one in house?.secret(of: one.id).map { (one, $0) } } }

    // MARK: Which one is asked

    /// Nil to let each Mac be asked.
    public func choose(_ primary: UUID?) {
        guard !peers.isEmpty, primary == nil || primary == id || peers.contains(where: { $0.id == primary }), primary != order.primary else { return }
        kept.order = SwarmOrder(primary: primary, turn: order.turn + 1)
        write()
        apply()
        Task { await sync() }
    }

    private func adopt(_ new: SwarmOrder) {
        // One that this Mac does not know yet would lock it behind a stranger.
        guard new.isAfter(order), new.primary == nil || new.primary == id || peers.contains(where: { $0.id == new.primary }) else { return }
        kept.order = new
        write()
        apply()
    }

    private func answer(_ member: UUID, _ message: SwarmMessage) -> SwarmReply {
        guard let house, peers.contains(where: { $0.id == member }) else { return .refused("unknown") }
        switch message {
        case .introduce(let peer, let secret):
            guard peer.id != id, peer.isSound, secret.count >= 32 else { return .refused("unsound") }
            // Who it is was settled at the first meeting: only the secret of the two may change.
            do {
                if let known = peers.first(where: { $0.id == peer.id }) { try house.keep(known, secret: secret); peersChanged() } else { try add(peer, secret, at: nil) }
            } catch { return .refused("keychain") }
            return .done
        case .moved(let peer):
            guard peer.id == member, peer.isSound, var node = peers.first(where: { $0.id == member }) else { return .refused("unsound") }
            (node.name, node.port, node.others) = (peer.name, peer.port, peer.addresses)
            do { try house.keep(node, secret: nil) } catch { return .refused("disk") }
            peersChanged()
            return .done
        case .follow(let order):
            adopt(order)
            return .order(self.order)
        case .removed(let one):
            do { if one == id { try dropAll() } else if peers.contains(where: { $0.id == one }) { try drop(one) } } catch { return .refused("keychain") }
            return .done
        case .room(let model):
            guard model.isSound else { return .refused("unsound") }
            return .room(house.room(for: model))
        case .download(let model):
            guard model.isSound else { return .refused("unsound") }
            if house.room(for: model).canStart { house.download(model) }
            return .room(house.room(for: model))
        case .cancel(let model):
            house.cancel(model)
            return .done
        case .load:
            let now = house.currentLoad()
            return .load(now.load, isWorking: now.isWorking)
        case .requests:
            return .requests(house.requests())
        case .shelf:
            return .shelf(house.shelf())
        case .start(let key, let evenIfWorking, let engine, let context):
            return house.start(shelved: key, engine: engine, context: context, evenIfWorking: evenIfWorking).map(SwarmReply.hindered) ?? .shelf(house.shelf())
        case .stop(let evenIfWorking):
            return house.stop(evenIfWorking: evenIfWorking).map(SwarmReply.hindered) ?? .shelf(house.shelf())
        case .update:
            return house.update().map(SwarmReply.hindered) ?? .shelf(house.shelf())
        }
    }

    private func follow() {
        guard watch == nil else { return }
        watch = Task { [weak self] in
            while let self, !Task.isCancelled, !peers.isEmpty {
                await sync()
                // Also what could not be applied at once, such as a model that was answering.
                if lacksSecrets { peersChanged() } else { apply() }
                try? await Task.sleep(for: .seconds(15))
            }
            self?.watch = nil
        }
    }

    /// Tells the others the order, and learns theirs: the latest one wins.
    public func sync() async {
        guard !isSyncing else { syncsAgain = true; return }
        isSyncing = true
        defer { isSyncing = false }
        repeat {
            syncsAgain = false
            await syncOnce()
        } while syncsAgain
    }

    private func syncOnce() async {
        let order = order, own = house?.own(id), isMoved = own != nil && own != told
        var wasTold = true
        await withTaskGroup(of: (UUID, Result<SwarmReply, Swarm.Failure>, String?).self) { group in
            for (peer, secret) in reachable(peers) {
                group.addTask {
                    do {
                        let reply = try await Swarm.send(.follow(order), to: peer, secret: secret, seconds: 6)
                        if isMoved, let own { _ = try await Swarm.send(.moved(own), to: peer, secret: secret, seconds: 6) }
                        return (peer.id, .success(reply), nil)
                    } catch Swarm.Failure.stranger { return (peer.id, .failure(.stranger), nil) } catch {
                        let other = SwarmPeer(id: peer.id, name: peer.name, addresses: (peer.others ?? []).filter { $0 != peer.host }, port: peer.port, certificate: peer.certificate ?? "")
                        return (peer.id, .failure(.unreachable), await Swarm.reach(other, secret: secret, first: nil))
                    }
                }
            }
            for await (peer, result, place) in group {
                // Removed while it was asked.
                guard var node = peers.first(where: { $0.id == peer }) else { continue }
                switch result {
                case .success(let reply):
                    troubles[peer] = nil
                    if case .order(let theirs) = reply { adopt(theirs) }
                case .failure(let why):
                    wasTold = false
                    if let place { node.host = place; try? house?.keep(node, secret: nil); peersChanged() }
                    troubles[peer] = why == .stranger ? .stranger : .unreachable
                }
            }
        }
        if isMoved, wasTold { told = own }
        for gone in kept.gone ?? [] {
            guard let (node, secret) = reachable(peers).first(where: { $0.0.id == gone.told }), troubles[gone.told] == nil,
                  (try? await Swarm.send(.removed(gone.one), to: node, secret: secret, seconds: 6)) == .done else { continue }
            kept.gone?.removeAll { $0 == gone }
            write()
        }
        await introduce()
    }

    /// Each Mac of the swarm learns to know those that were paired with another one.
    private func introduce() async {
        for owed in kept.owed ?? [] {
            guard let one = reachable(peers).first(where: { $0.0.id == owed.one }), let other = reachable(peers).first(where: { $0.0.id == owed.other }), let secret = try? Pairing.newSecret() else { continue }
            func peer(_ node: Node) -> SwarmPeer { SwarmPeer(id: node.id, name: node.name, addresses: [node.host] + (node.others ?? []).filter { $0 != node.host }, port: node.port, certificate: node.certificate ?? "") }
            guard (try? await Swarm.send(.introduce(peer(other.0), secret: secret), to: one.0, secret: one.1)) == .done,
                  (try? await Swarm.send(.introduce(peer(one.0), secret: secret), to: other.0, secret: other.1)) == .done else { continue }
            kept.owed?.removeAll { $0 == owed }
            write()
        }
    }

    /// What the others use now. Those that do not tell are left out.
    public func loads() async -> [UUID: (load: MacLoad, isWorking: Bool)] {
        await withTaskGroup(of: (UUID, SwarmReply?).self) { group in
            for (peer, secret) in reachable(peers) { group.addTask { (peer.id, try? await Swarm.send(.load, to: peer, secret: secret, seconds: 5)) } }
            var all: [UUID: (load: MacLoad, isWorking: Bool)] = [:]
            for await (peer, reply) in group { if case .load(let load, let isWorking) = reply { all[peer] = (load, isWorking) } }
            return all
        }
    }

    public enum Sight: Hashable, Sendable {
        case requests(RequestDigest)
        /// An older one tells no more.
        case load(MacLoad)
        case nothing
    }

    /// What one of the others does now.
    public func look(at peer: UUID) async -> Sight {
        guard let (node, secret) = reachable(peers).first(where: { $0.0.id == peer }) else { return .nothing }
        do {
            guard case .requests(let digest) = try await Swarm.send(.requests, to: node, secret: secret, seconds: 5) else { return .nothing }
            return .requests(digest.received())
        } catch Swarm.Failure.foreign {
            guard case .load(let load, _) = try? await Swarm.send(.load, to: node, secret: secret, seconds: 5) else { return .nothing }
            return .load(load)
        } catch { return .nothing }
    }

    // MARK: The model of another one

    public enum Outcome: Hashable, Sendable {
        case done, unreachable
        case hindered(SwarmObstacle)
    }

    public func lookAtShelf(of peer: UUID) async { _ = await ask(.shelf, peer) }

    public func start(_ model: SwarmShelf.Model, with engine: Engine? = nil, context: Int? = nil, on peer: UUID, evenIfWorking: Bool = false) async -> Outcome {
        await ask(.start(model.key, evenIfWorking: evenIfWorking, engine: engine, context: context), peer)
    }

    public func stop(on peer: UUID, evenIfWorking: Bool = false) async -> Outcome { await ask(.stop(evenIfWorking: evenIfWorking), peer) }

    public func update(_ peer: UUID) async -> Outcome { await ask(.update, peer) }

    private func ask(_ message: SwarmMessage, _ peer: UUID) async -> Outcome {
        let turn = turns[peer, default: 0] + 1
        turns[peer] = turn
        guard let (node, secret) = reachable(peers).first(where: { $0.0.id == peer }) else { return .unreachable }
        var reply: SwarmReply?, isForeign = false
        do { reply = try await Swarm.send(message, to: node, secret: secret, seconds: 8) } catch { isForeign = error as? Swarm.Failure == .foreign }
        // Removed while it was asked.
        guard peers.contains(where: { $0.id == peer }) else { return .unreachable }
        // A later question may have had its answer first.
        let isLatest = turns[peer] == turn
        switch reply {
        case .shelf(let shelf):
            if isLatest, shelves[peer] != .some(shelf) { shelves[peer] = .some(shelf) }
            return .done
        case .hindered(let obstacle): return .hindered(obstacle)
        default:
            if !isLatest { return .unreachable }
            if isForeign { shelves[peer] = .some(nil) } else { shelves.removeValue(forKey: peer) }
            return .unreachable
        }
    }

    // MARK: A model on all of them

    /// Asks each Mac whether it can take the model, and how far it is.
    public func look(at model: SwarmModel) async { await tell(.room(model), model.id, to: peers) }

    /// Each Mac that can take it downloads it by itself, with its own token.
    public func download(_ model: SwarmModel) async {
        if let house, house.room(for: model).canStart { house.download(model) }
        await tell(.download(model), model.id, to: peers)
    }

    public func cancel(_ model: SwarmModel, on peer: UUID) async {
        await tell(.cancel(model.id), model.id, to: peers.filter { $0.id == peer })
        await look(at: model)
    }

    private func tell(_ message: SwarmMessage, _ model: String, to some: [Node]) async {
        await withTaskGroup(of: (UUID, SwarmReply?).self) { group in
            for (peer, secret) in reachable(some) { group.addTask { (peer.id, try? await Swarm.send(message, to: peer, secret: secret, seconds: 8)) } }
            for await (peer, reply) in group {
                if case .room(let room) = reply { rooms[model, default: [:]][peer] = .some(room) } else if reply == nil { rooms[model, default: [:]][peer] = .some(nil) }
            }
        }
    }
}
