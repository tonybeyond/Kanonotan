import Foundation
import Synchronization
import Testing
@testable import KanonotanKit

@Suite struct SwarmTests {
    private func peer(_ name: String, _ authority: PrivateAuthority, port: Int = 8010) -> SwarmPeer {
        SwarmPeer(id: UUID(), name: name, addresses: ["127.0.0.1"], port: port, certificate: authority.pem)
    }

    @Test func readsACodeAsItIsTyped() throws {
        let code = try Pairing.newCode()
        let next = try Pairing.newCode()
        #expect(code.wholeMatch(of: /[A-Z2-9]{4}(-[A-Z2-9]{4}){3}/) != nil && next != code)
        #expect(Pairing.code(in: " " + code.lowercased().replacing("-", with: " ")) == Pairing.code(in: code))
        #expect(Pairing.code(in: "ABCD") == nil && Pairing.code(in: String(repeating: "0", count: 16)) == nil && Pairing.code(in: "") == nil)
    }

    @Test(.timeLimit(.minutes(1))) func pairsWithTheRightCodeOnce() async throws {
        let a = peer("A", try PrivateAuthority()), b = peer("B", try PrivateAuthority()), met = Mutex<[(SwarmPeer, String, String)]>([])
        let port = try #require(Relay.freePort(from: 25_500))
        let host = try Pairing.Host(port: port) { one, _, secret, address in met.withLock { $0.append((one, secret, address)) }; return .success(b) }
        defer { host.stop() }
        await #expect(throws: Pairing.Failure.wrongCode) { try await Pairing.join("127.0.0.1", port: port, code: "AAAA-AAAA-AAAA-AAAA", as: a) }
        #expect(met.withLock { $0.isEmpty })
        let (found, secret) = try await Pairing.join("127.0.0.1", port: port, code: host.code.lowercased(), as: a)
        let seen = try #require(met.withLock { $0.first })
        #expect(found == b && seen.0 == a && seen.1 == secret && seen.2 == "127.0.0.1" && secret.count > 60)
        // A code serves once.
        await #expect(throws: Pairing.Failure.wrongCode) { try await Pairing.join("127.0.0.1", port: port, code: host.code, as: a) }
        host.stop()
        await #expect(throws: Pairing.Failure.unreachable) { try await Pairing.join("127.0.0.1", port: port, code: host.code, as: a) }
    }

    @Test func sealsForOneUseOnly() throws {
        let code = try Pairing.newCode(), a = peer("A", try PrivateAuthority()), question = Pairing.Question(peer: a, secret: "s")
        let sealed = try Pairing.seal(question, code, "question"), other = try Pairing.seal(question, code, "question")
        #expect(Pairing.open(sealed, as: Pairing.Question.self, code, "question")?.peer == a && !String(decoding: sealed, as: UTF8.self).contains("name"))
        #expect(Pairing.open(sealed, as: Pairing.Question.self, code, "answer") == nil && Pairing.open(sealed + [0], as: Pairing.Question.self, code, "question") == nil)
        let answer = try Pairing.seal(Pairing.Answer(peer: a), code, "answer", after: sealed)
        #expect(Pairing.open(answer, as: Pairing.Answer.self, code, "answer", after: sealed) != nil && Pairing.open(answer, as: Pairing.Answer.self, code, "answer", after: other) == nil)
    }

    @Test func refusesAPeerThatMakesNoSense() throws {
        let good = peer("A", try PrivateAuthority())
        var bad = [good, good, good, good]
        bad[0].certificate = "x"; bad[1].port = 0; bad[2].addresses = ["1.2.3.4/evil"]; bad[3].name = ""
        #expect(good.isSound && bad.allSatisfy { !$0.isSound })
        for id in ["a/b", "a/b:Q4_K_M", "nokeepai/Qwen4-35B.x:Q4"] { #expect(SwarmModel(id: id, size: 1, shape: nil).isSound, "\(id)") }
        for id in ["", "a", "--help", "-a/b", "a/-b", "a/../b", "/a/b", "a/b c", "a/b:", "a/b/c", "a/b\n"] { #expect(!SwarmModel(id: id, size: 1, shape: nil).isSound, "\(id)") }
    }

    @Test func followsTheLatestOrder() {
        let a = UUID(), b = UUID(), first = SwarmOrder(primary: a, turn: 1), second = SwarmOrder(primary: b, turn: 1)
        #expect(first.isAfter(SwarmOrder()) && !first.isAfter(first) && first.isAfter(second) != second.isAfter(first))
        #expect(SwarmOrder(primary: nil, turn: 2).isAfter(first))
    }

    /// Between two Macs, each with its certificate and its own secret.
    @Test(.timeLimit(.minutes(1))) func answersItsOwnAndThePrimaryOnly() async throws {
        let server = try FakeServer(from: 25_600, reply: ["HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"]), port = try #require(Relay.freePort(from: 25_650)), authority = try PrivateAuthority()
        let one = UUID(), two = UUID(), heard = Mutex<[UUID]>([])
        let gate = SwarmGate { who, message in
            heard.withLock { $0.append(who) }
            return message == .removed(one) ? .done : .refused("no")
        }
        gate.set([one: "secret-one", two: "secret-two"])
        let relay = try Relay(port: port, reach: .network(key: "guest", identity: authority.identity(addresses: ["127.0.0.1"], names: []), swarm: gate), target: server.port)
        defer { relay.stop() }
        let node = Node(name: "n", host: "127.0.0.1", port: port, certificate: authority.pem)
        #expect(try await Swarm.send(.removed(one), to: node, secret: "secret-one") == .done)
        #expect(try await Swarm.send(.cancel("a/b"), to: node, secret: "secret-two") == .refused("no"))
        #expect(heard.withLock { $0 } == [one, two])
        // The key of a guest gives the model, not the swarm.
        for secret in ["guest", "", "other"] { #expect(try await Swarm.failure(.removed(one), to: node, secret: secret) != nil, "\(secret)") }
        await #expect(throws: Swarm.Failure.stranger) { try await Swarm.send(.removed(one), to: node, secret: "other") }
        var clear = node
        clear.certificate = nil
        await #expect(throws: Swarm.Failure.unreachable) { try await Swarm.send(.removed(one), to: clear, secret: "secret-one") }
        #expect(heard.withLock { $0.count } == 2)
        func status(_ key: String) -> Int? { Wire.get("/v1/models", from: Fleet.Member(node, key: key))?.status }
        #expect(status("guest") == 200 && status("secret-one") == 200 && status("other") == 401)
        gate.only(one, refusal: "ask the other one")
        #expect(status("guest") == 403 && status("secret-two") == 403 && status("secret-one") == 200)
        #expect(try await Swarm.send(.removed(one), to: node, secret: "secret-two") == .done)
        gate.only(nil, refusal: nil)
        gate.set([two: "secret-two"])
        #expect(status("guest") == 200 && status("secret-one") == 401)
        #expect(await Swarm.reach(SwarmPeer(id: two, name: "n", addresses: ["127.0.0.2", "127.0.0.1"], port: port, certificate: authority.pem), secret: "secret-two", first: nil) == "127.0.0.1")
    }

    @Test func refusesTheAppsOfThisMac() async throws {
        let server = try FakeServer(from: 25_700, reply: ["HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"]), port = try #require(Relay.freePort(from: 25_750))
        let relay = try Relay(port: port, reach: .thisMac, target: server.port)
        defer { relay.stop() }
        func ask() -> (status: Int, body: Data)? { Wire.get("/v1/models", from: Fleet.Member(Node(name: "", host: "127.0.0.1", port: port), key: nil)) }
        #expect(ask()?.status == 200)
        relay.refuse(with: "ask the other Mac, \"16/2\"")
        let got = try #require(ask())
        #expect(got.status == 403 && String(decoding: got.body, as: UTF8.self).contains("ask the other Mac") && (try? JSONSerialization.jsonObject(with: got.body)) != nil && server.requests.count == 1)
        relay.refuse(with: nil)
        #expect(ask()?.status == 200)
    }
}

extension Swarm {
    static func failure(_ message: SwarmMessage, to node: Node, secret: String) async throws -> (any Error)? {
        do { _ = try await send(message, to: node, secret: secret); return nil } catch { return error }
    }
}

/// A Mac of a swarm, all but its app.
@MainActor private final class FakeMac: SwarmHouse {
    let name: String, port: Int, authority: PrivateAuthority, control: SwarmControl, target: Int
    var peers: [Node] = [], secrets: [UUID: String] = [:], refusal: String?, downloads: [String] = []
    var verdict = MemoryFit.Verdict.comfortable
    var now = MacLoad(memory: 36, used: 30, pressure: .high, processor: 0.5, graphics: 0.25)
    func currentLoad() -> (load: MacLoad, isWorking: Bool) { (now, true) }
    private var relay: Relay?
    let file = FileManager.default.temporaryDirectory.appending(path: "kanonotan-swarm-\(UUID().uuidString).json")

    init(_ name: String, port: Int, pairing: Int, target: Int) throws {
        (self.name, self.port, self.target) = (name, port, target)
        authority = try PrivateAuthority()
        control = SwarmControl(file: file, pairingPort: pairing)
        control.begin(in: self)
    }

    func secret(of peer: UUID) -> String? { secrets[peer] }
    func keep(_ peer: Node, secret: String?) throws {
        peers.removeAll { $0.id == peer.id }
        peers.append(peer)
        if let secret { secrets[peer.id] = secret }
    }
    func forget(_ peer: UUID) throws { peers.removeAll { $0.id == peer }; secrets[peer] = nil }
    func open(to gate: SwarmGate?) {
        if let gate, relay == nil {
            relay = try? Relay(port: port, reach: .network(key: "", identity: try? authority.identity(addresses: ["127.0.0.1"], names: []), swarm: gate), target: target)
        } else if gate == nil { relay?.stop(); relay = nil }
    }
    var isListening: Bool { relay != nil }
    func own(_ id: UUID) -> SwarmPeer? { SwarmPeer(id: id, name: name, addresses: ["127.0.0.1"], port: port, certificate: authority.pem) }
    func play(_ role: SwarmControl.Role, refusal: String?) { self.refusal = refusal }
    func room(for model: SwarmModel) -> SwarmRoom { SwarmRoom(verdict: verdict, hasDisk: true, hasSplash: true, step: downloads.contains(model.id) ? .running(0.5) : .absent) }
    var models = [SwarmShelf.Model(key: "splash a/b", title: "a/b", size: 8, verdict: .comfortable, ways: [.init(.splash, verdict: .comfortable), .init(.llama, verdict: .tight)])], served: String?, engine: Engine?, context: Int?, isWorking = false
    var journal = RequestJournal()
    func requests() -> RequestDigest { RequestDigest(journal, model: served, load: now, now: .now - 3_600) }
    func shelf() -> SwarmShelf { SwarmShelf(models: models, step: served == nil ? .stopped : .ready, title: served, key: served, engine: engine, context: context, update: version) }
    var version = SwarmUpdate(version: "0.19", build: 20, isAllowed: false, hasFeed: true)
    func update() -> SwarmObstacle? {
        guard version.isAllowed else { return .notAllowed }
        version.step = .checking
        return nil
    }
    func start(shelved key: String, engine: Engine?, context: Int?, evenIfWorking: Bool) -> SwarmObstacle? {
        guard models.contains(where: { $0.key == key }) else { return .gone }
        if isWorking, !evenIfWorking { return .working }
        (served, self.engine, self.context) = (key, engine ?? .splash, context)
        return nil
    }
    func stop(evenIfWorking: Bool) -> SwarmObstacle? {
        if isWorking, !evenIfWorking { return .working }
        served = nil
        return nil
    }
    func download(_ model: SwarmModel) { downloads.append(model.id) }
    func cancel(_ model: String) { downloads.removeAll { $0 == model } }
    func end() { relay?.stop(); relay = nil; control.hide(); try? FileManager.default.removeItem(at: file) }

    /// What this Mac gets when it asks another for its model.
    func asks(_ other: FakeMac) -> Int? {
        guard let node = peers.first(where: { $0.id == other.control.id }) else { return nil }
        return Wire.get("/v1/models", from: Fleet.Member(node, key: secrets[node.id]))?.status
    }
}

@MainActor private func soon(_ seconds: Double = 12, _ isTrue: () -> Bool) async -> Bool {
    let end = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < end { if isTrue() { return true }; try? await Task.sleep(for: .milliseconds(50)) }
    return isTrue()
}

@MainActor @Suite(.serialized) struct SwarmControlTests {
    @Test(.timeLimit(.minutes(1))) func makesASwarmOfThree() async throws {
        let server = try FakeServer(from: 25_800, reply: ["HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"])
        var macs: [FakeMac] = []
        for name in ["A", "B", "C"] { macs.append(try FakeMac(name, port: try #require(Relay.freePort(from: 25_850 + 20 * macs.count)), pairing: try #require(Relay.freePort(from: 25_950 + 20 * macs.count)), target: server.port)) }
        let (a, b, c) = (macs[0], macs[1], macs[2])
        defer { macs.forEach { $0.end() } }
        #expect(a.control.role == .alone && !a.isListening)
        // A code opens nothing else, and is not lost to a Mac that is refused.
        try a.control.show()
        let first = try #require(a.control.shown?.code)
        #expect(!a.isListening)
        await #expect(throws: SwarmControl.Failure.pairing(.refused(Pairing.isItself))) { try await a.control.join("127.0.0.1", code: first) }
        await #expect(throws: SwarmControl.Failure.pairing(.refused(Pairing.isItself))) { try await a.control.join("127.0.0.1", code: first) }
        // B types the code of A, and each knows the other at once.
        func pair(_ shows: FakeMac, _ types: FakeMac, _ port: Int) async throws {
            try shows.control.show()
            let code = try #require(shows.control.shown?.code)
            try await types.control.join("127.0.0.1:\(port)", code: code)
        }
        try await pair(a, b, a.control.door)
        #expect(a.peers.map(\.name) == ["B"] && b.peers.map(\.name) == ["A"] && a.control.role == .open && b.control.role == .open)
        #expect(a.secrets[b.control.id] == b.secrets[a.control.id] && a.asks(b) == 200 && b.asks(a) == 200)
        #expect(await soon { a.control.shown == nil })
        // The others know it by its id, even after a restart.
        #expect(SwarmControl(file: a.file).id == a.control.id)
        // C joins B, and A hears of it.
        try await pair(b, c, b.control.door)
        #expect(await soon { a.peers.count == 2 && c.peers.count == 2 })
        #expect(a.asks(c) == 200 && c.asks(a) == 200 && a.secrets[c.control.id] != b.secrets[c.control.id])
        // One primary: the others answer it alone, and say where it is.
        b.control.choose(a.control.id)
        #expect(await soon { a.control.role == .primary && c.control.role == .secondary(a.control.id) })
        #expect(b.refusal?.contains("A, at https://127.0.0.1:\(a.port)/v1") == true && a.refusal == nil)
        // One by one, to tell which failed: it did once in some thirty runs, without a known reason.
        let answers = (a.asks(b), a.asks(c), b.asks(c), b.asks(a))
        #expect(answers.0 == 200)
        #expect(answers.1 == 200)
        #expect(answers.2 == 403)
        #expect(answers.3 == 200)
        // One model for all those that can take it.
        c.verdict = .tooLarge
        let model = SwarmModel(id: "a/b:Q4", size: 1, shape: nil)
        await a.control.download(model)
        #expect(a.downloads == ["a/b:Q4"] && b.downloads == ["a/b:Q4"] && c.downloads.isEmpty)
        #expect(a.control.rooms["a/b:Q4"]?[b.control.id]??.step == .running(0.5) && a.control.rooms["a/b:Q4"]?[c.control.id]??.fit == .tooLarge)
        await a.control.cancel(model, on: b.control.id)
        #expect(b.downloads.isEmpty)
        // Two swarms do not mix.
        let d = try FakeMac("D", port: try #require(Relay.freePort(from: 26_010)), pairing: try #require(Relay.freePort(from: 26_030)), target: server.port)
        let e = try FakeMac("E", port: try #require(Relay.freePort(from: 26_050)), pairing: try #require(Relay.freePort(from: 26_070)), target: server.port)
        defer { d.end(); e.end() }
        try await pair(d, e, d.control.door)
        try d.control.show()
        let code = try #require(d.control.shown?.code)
        await #expect(throws: SwarmControl.Failure.pairing(.refused(Pairing.hasOthers))) { try await c.control.join("127.0.0.1:\(d.control.door)", code: code) }
        // One that was away hears later who was taken out.
        c.open(to: nil)
        try a.control.remove(b.control.id)
        #expect(await soon { b.control.role == .alone })
        #expect(c.peers.count == 2)
        c.open(to: c.control.gate)
        try? await Task.sleep(for: .milliseconds(200))
        await a.control.sync()
        #expect(await soon { c.peers.map(\.name) == ["A"] })
        #expect(a.asks(c) == 200)
        try await pair(a, b, a.control.door)
        #expect(await soon { b.peers.count == 2 && c.peers.count == 2 })
        // One that leaves is free again, and forgotten everywhere.
        try c.control.leave()
        #expect(c.control.role == .alone && c.refusal == nil && c.secrets.isEmpty && !c.isListening)
        #expect(await soon { a.peers.count == 1 && b.peers.count == 1 })
        // Without its primary, a Mac opens again.
        try b.control.remove(a.control.id)
        #expect(b.control.role == .alone && b.refusal == nil)
        #expect(await soon { a.control.role == .alone && a.peers.isEmpty })
    }

    /// A Mac that was away learns the order when it is back.
    @Test(.timeLimit(.minutes(1))) func catchesUp() async throws {
        let server = try FakeServer(from: 26_100, reply: ["HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"])
        let a = try FakeMac("A", port: try #require(Relay.freePort(from: 26_150)), pairing: try #require(Relay.freePort(from: 26_170)), target: server.port)
        let b = try FakeMac("B", port: try #require(Relay.freePort(from: 26_190)), pairing: try #require(Relay.freePort(from: 26_210)), target: server.port)
        defer { a.end(); b.end() }
        try a.control.show()
        await #expect(throws: SwarmControl.Failure.notACode) { try await b.control.join("127.0.0.1", code: "x") }
        try await b.control.join("127.0.0.1:\(a.control.door)", code: try #require(a.control.shown?.code))
        #expect(await soon { a.control.shown == nil })
        let told = await a.control.loads()
        #expect(told.count == 1 && told[b.control.id]?.load == b.now && told[b.control.id]?.isWorking == true)
        // What B does, without the words of its engine, and on the clock of A.
        b.journal.take(line: "2026-12-29 16:11:24 Started · request 1 · input 1,000 · cached 200")
        b.journal.take(line: "2026-12-29 16:11:30 Error · request 1 · words of the prompt")
        let first = try #require(b.journal.entries.first)
        #expect(first.step == .failed("words of the prompt"))
        guard case .requests(let digest) = await a.control.look(at: b.control.id) else { Issue.record("no digest"); return }
        #expect(digest.entries.map(\.step) == [.failed("")] && digest.entries[0].prompt == 1_000 && digest.load == b.now && digest.model == nil)
        #expect(abs(digest.entries[0].start.timeIntervalSince(first.start) - 3_600) < 5)
        #expect(await a.control.look(at: UUID()) == .nothing)
        // A starts and stops the model of B, and never the one that answers somebody without a word of the user.
        await a.control.lookAtShelf(of: b.control.id)
        #expect(a.control.shelves[b.control.id] == .some(b.shelf()))
        let model = try #require(b.models.first), other = SwarmShelf.Model(key: "local /etc/passwd", title: "x", size: 1, verdict: .comfortable)
        #expect(await a.control.start(other, on: b.control.id) == .hindered(.gone) && b.served == nil)
        #expect(await a.control.start(model, on: b.control.id) == .done && b.served == model.key)
        #expect(a.control.shelves[b.control.id]??.step == .ready && a.served == nil)
        // With the engine that the user picks, when there is a choice.
        #expect(a.control.shelves[b.control.id]??.engine == .splash && a.control.shelves[b.control.id]??.models.first?.engines.map(\.engine) == [.splash, .llama])
        #expect(await a.control.start(model, with: .llama, context: 65_536, on: b.control.id) == .done && a.control.shelves[b.control.id]??.engine == .llama)
        #expect(a.control.shelves[b.control.id]??.context == 65_536)
        b.isWorking = true
        #expect(await a.control.stop(on: b.control.id) == .hindered(.working) && b.served == model.key)
        #expect(await a.control.stop(on: b.control.id, evenIfWorking: true) == .done && b.served == nil)
        #expect(a.control.shelves[b.control.id]??.step == .stopped)
        #expect(await a.control.start(model, on: UUID()) == .unreachable)
        // An update is up to the user of B.
        #expect(await a.control.update(b.control.id) == .hindered(.notAllowed) && b.version.step == .idle)
        b.version.isAllowed = true
        #expect(await a.control.update(b.control.id) == .done && a.control.shelves[b.control.id]??.update.step == .checking)
        b.open(to: nil)
        #expect(await a.control.loads().isEmpty)
        #expect(await a.control.look(at: b.control.id) == .nothing)
        #expect(await a.control.start(model, on: b.control.id) == .unreachable && a.control.shelves.isEmpty)
        a.control.choose(a.control.id)
        #expect(await soon { a.control.troubles[b.control.id] == .unreachable })
        #expect(b.control.role == .open)
        b.open(to: b.control.gate)
        await b.control.sync()
        // One that was under way goes on in the background.
        #expect(await soon { b.control.role == .secondary(a.control.id) })
        // A no longer knows it: nothing is undone by itself.
        a.secrets = [:]
        a.control.gate.set([:])
        await b.control.sync()
        #expect(await soon { b.control.troubles[a.control.id] == .stranger } && b.control.role == .secondary(a.control.id))
        try b.control.leave()
        #expect(b.control.role == .alone)
    }

    /// A Mac of 0.19 or 0.20 names no engine, and one of a later version may name others.
    @Test func startsAcrossVersions() throws {
        func read<T: Decodable>(_ text: String, _: T.Type = T.self) throws -> T { try JSONDecoder().decode(T.self, from: Data(text.utf8)) }
        #expect(try read(#"{"start":{"_0":"splash a/b","evenIfWorking":true}}"#) == SwarmMessage.start("splash a/b", evenIfWorking: true, engine: nil, context: nil))
        // What an older one reads is as it was: the word is only there where an engine was picked, which it never proposes.
        let plain = try JSONEncoder().encode(SwarmMessage.start("splash a/b", evenIfWorking: false, engine: nil, context: nil))
        #expect(!String(decoding: plain, as: UTF8.self).contains(/engine|context/))
        let old: SwarmShelf = try read(#"{"models":[{"key":"k","title":"t","size":1,"verdict":"tight"}],"step":{"ready":{}},"key":"k","title":"t","update":{"version":"0.20","build":22,"isAllowed":false,"hasFeed":true,"step":{"idle":{}}}}"#)
        #expect(old.engine == nil && old.models[0].engines.isEmpty && old.models[0].fit == .tight && old.isRunning)
        let later: SwarmShelf.Model = try read(#"{"key":"k","title":"t","size":1,"verdict":"tight","ways":[{"name":"other","verdict":"tight"},{"name":"llama","verdict":"new"}]}"#)
        #expect(later.engines.map(\.engine) == [.llama] && later.engines[0].fit == .unknown && later.wait == nil && later.engines[0].context == nil && !later.engines[0].suitsAgents)
    }

    /// From what each Mac holds to the model that runs there, as the sheet of the suggested setup does.
    @Test(.timeLimit(.minutes(1))) func setsUpASwarm() async throws {
        let server = try FakeServer(from: 27_300, reply: ["HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"])
        let a = try FakeMac("A", port: try #require(Relay.freePort(from: 27_350)), pairing: try #require(Relay.freePort(from: 27_370)), target: server.port)
        let b = try FakeMac("B", port: try #require(Relay.freePort(from: 27_390)), pairing: try #require(Relay.freePort(from: 27_410)), target: server.port)
        defer { a.end(); b.end() }
        func model(_ name: String, _ size: Int64, _ speed: Double, _ engine: Engine, _ context: Int?) -> SwarmShelf.Model {
            .init(key: name, title: name, size: size, verdict: .comfortable, ways: [.init(engine, verdict: .comfortable, context: context, suitsAgents: true)], wait: AgentWait(measured: speed))
        }
        a.models = [model("quick", 10, 2_000, .splash, nil)]
        b.models = [model("large", 40, 300, .llama, 65_536), model("quick", 10, 3_000, .splash, nil)]
        try a.control.show()
        try await b.control.join("127.0.0.1:\(a.control.door)", code: try #require(a.control.shown?.code))
        await a.control.lookAtShelf(of: b.control.id)
        let told = try #require(a.control.shelves[b.control.id] ?? nil)
        let plan = SwarmPlan([a.control.id: a.shelf(), b.control.id: told]), pick = try #require(plan.picks[b.control.id])
        #expect(pick.part == .big && pick.model.key == "large" && plan.picks[a.control.id]?.part == .quick && !pick.isDone(on: told))
        // It answers somebody: left alone.
        b.isWorking = true
        #expect(await a.control.start(pick.model, with: pick.way.engine, context: pick.way.context, on: b.control.id) == .hindered(.working) && b.served == nil)
        b.isWorking = false
        #expect(await a.control.start(pick.model, with: pick.way.engine, context: pick.way.context, on: b.control.id) == .done)
        #expect(b.served == "large" && b.engine == .llama && b.context == 65_536)
        // The same answer tells that it is done, and the proposal stays the same.
        let after = try #require(a.control.shelves[b.control.id] ?? nil)
        #expect(pick.isDone(on: after) && SwarmPlan([a.control.id: a.shelf(), b.control.id: after]).picks == plan.picks)
    }
}
