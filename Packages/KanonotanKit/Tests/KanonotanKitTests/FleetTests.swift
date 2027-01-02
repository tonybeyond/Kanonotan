import Foundation
import Network
import Synchronization
import Testing
@testable import KanonotanKit

private func body(_ first: String, more: String = "", model: String = "kanonotan") -> String {
    #"{"messages":[{"role":"system","content":"Be brief"},{"role":"user","content":"\#(first)"}\#(more)],"model":"\#(model)","max_tokens":100}"#
}

private func request(_ first: String, more: String = "") throws -> FleetRequest { try #require(FleetRequest(Data(body(first, more: more).utf8))) }

private func ask(_ port: Int, _ path: String = "/v1/chat/completions", _ body: String?, headers: [String: String] = [:]) async throws -> (String, Int) {
    var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)\(path)")), timeoutInterval: 15)
    if let body { (request.httpMethod, request.httpBody) = ("POST", Data(body.utf8)) }
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
    return (String(decoding: data, as: UTF8.self), (response as? HTTPURLResponse)?.statusCode ?? 0)
}

private func reply(_ status: Int, _ body: String) -> [String] { ["HTTP/1.1 \(status) X\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"] }

/// A fleet of this Mac and others whose state is told, not asked.
private func fleet(here: NodeHealth?, _ others: [(Fleet.Member, NodeHealth)], herePort: Int = 1, hereFirst: Bool = false) -> Fleet {
    let fleet = Fleet(), own = Fleet.Member(port: herePort)
    fleet.set(hereFirst ? [own] + others.map(\.0) : others.map(\.0) + [own])
    fleet.setHere(here)
    for (member, health) in others { fleet.learn(member.id, health, nil) }
    return fleet
}

private func member(_ name: String, port: Int = 1, key: String? = nil) -> Fleet.Member { Fleet.Member(Node(name: name, host: "127.0.0.1", port: port), key: key) }

@Suite struct FleetTests {
    private let small = NodeHealth(model: "muse", context: 8_192, slots: 2, sharesContext: true)
    private let large = NodeHealth(model: "kanonotan", context: 200_000)

    @Test func fillsTheFirstThenTheNextAndKeepsConversations() throws {
        let pc = member("pc"), all = fleet(here: large, [(pc, small)])
        let (a, b, c) = (try request("a"), try request("b"), try request("c"))
        #expect(all.take(a)?.member == pc && all.take(b)?.member == pc)
        // Full: the next one goes to this Mac, and stays there once the PC is free.
        #expect(all.take(c)?.member.isHere == true)
        for one in [a, b] { all.leave(pc.id, one, .served) }
        all.leave(Fleet.Member.here, c, .served)
        #expect(all.take(try request("c", more: #",{"role":"assistant","content":"x"},{"role":"user","content":"next"}"#))?.member.isHere == true)
        #expect(all.take(a)?.member == pc)
        #expect(all.reports[pc.id]?.served == 2 && all.reports[pc.id]?.running == 1)
    }

    @Test func sendsWhatIsTooLongWhereItFits() throws {
        let pc = member("pc"), all = fleet(here: large, [(pc, small)])
        #expect(all.context == 200_000)
        #expect(all.take(try request("long"))?.member == pc)
        // The same conversation, grown past the context of the PC.
        let grown = try request("long", more: #",{"role":"assistant","content":"\#(String(repeating: "word ", count: 8_000))"}"#)
        #expect(grown.tokens > 8_192 && all.take(grown)?.member.isHere == true)
        // Too long for all: the longest context gets it anyway.
        let huge = try request(String(repeating: "word ", count: 200_000))
        #expect(all.take(huge)?.member.isHere == true)
    }

    @Test func movesUpTheListRatherThanWait() throws {
        let pc = member("pc"), here = Fleet.Member.here, all = fleet(here: large, [(pc, small)])
        let (a, b) = (try request("a"), try request("b"))
        // Both begin on this Mac, while the PC is away.
        #expect(all.take(a, except: [pc.id])?.member.isHere == true)
        all.leave(here, a, .served)
        #expect(all.take(b, except: [pc.id])?.member.isHere == true)
        // This Mac is at work on b: a goes up to the PC, and stays there even once this Mac is free.
        #expect(all.take(a)?.member == pc)
        all.leave(pc.id, a, .served)
        all.leave(here, b, .served)
        #expect(all.take(a)?.member == pc)
        // Free again, this Mac keeps b.
        #expect(all.take(b)?.member.isHere == true)
        all.leave(here, b, .served)
        // Never down the list: the PC is full, yet a waits there rather than be read again by this Mac.
        #expect(all.take(try request("c"))?.member == pc)
        #expect(all.take(a)?.member == pc && all.reports[pc.id]?.running == 3)
    }

    @Test func goesWhereItEndsFirst() throws {
        let pc = member("pc"), mini = member("mini"), here = Fleet.Member.here, all = fleet(here: large, [(pc, small), (mini, large)])
        let notes = String(repeating: "word ", count: 500)
        // Nobody is measured: the order of the user.
        let first = try request("first " + notes)
        #expect(all.take(first)?.member == pc)
        all.leave(pc.id, first, .served)
        all.learn(pc.id, Pace(read: 0.003, write: 0.05))
        all.learn(here, Pace(read: 0.011, write: 0.04))
        #expect(all.take(first)?.member == pc)
        all.leave(pc.id, first, .served)
        // Last in the list and far faster: it gets them all, even those that wait there.
        all.learn(mini.id, Pace(read: 0.0003, write: 0.005))
        let agents = try (0..<6).map { try request("agent \($0) " + notes) }
        #expect(agents.allSatisfy { all.take($0)?.member == mini })
        // Until the wait is longer than the work elsewhere.
        #expect(try (6..<12).contains { all.take(try request("agent \($0) " + notes))?.member == pc })
    }

    @Test func sparesALoadedComputer() throws {
        let one = member("one"), two = member("two"), busy = MacLoad(memory: 36, used: 20, graphics: 0.9), calm = MacLoad(memory: 36, used: 20, graphics: 0.1)
        for rule in Fleet.Rule.allCases {
            let all = fleet(here: nil, [(one, large), (two, large)])
            all.follow(rule)
            all.learn(one.id, Pace(read: 0.001, write: 0.01)); all.learn(two.id, Pace(read: 0.0015, write: 0.015))
            func place(_ tag: String) throws -> Fleet.Member? { let asked = try request("\(rule) \(tag)"), got = all.take(asked)?.member; all.leave(got?.id ?? "", asked, .served); return got }
            // One reading alone may be chance.
            #expect(!all.wantsLoadSoon)
            all.learn(one.id, load: busy)
            #expect(all.reports[one.id]?.isStrained == false && all.wantsLoadSoon)
            all.learn(one.id, load: busy)
            #expect(!all.wantsLoadSoon)
            #expect(all.reports[one.id]?.isStrained == true && all.reports[one.id]?.load == busy)
            #expect(try (0..<3).allSatisfy { try place("a \($0)") == two })
            // Asked for by its name, it still answers; and so it does where all of them are loaded.
            #expect(all.take(try request("named"), only: one.id)?.member == one)
            all.leave(one.id, try request("named"), .served)
            for _ in 0..<2 { all.learn(two.id, load: busy) }
            #expect(try place("b") != nil)
            // At rest again, it counts at once.
            all.learn(one.id, load: calm)
            #expect(all.reports[one.id]?.isStrained == false)
            #expect(try place("c") == one)
        }
    }

    @Test func itsOwnWorkIsNotALoad() throws {
        let pc = member("pc"), all = fleet(here: nil, [(pc, large)]), busy = MacLoad(memory: 36, used: 20, processor: 1, graphics: 1)
        for _ in 0..<3 { all.learn(pc.id, load: busy, isWorking: true) }
        #expect(all.reports[pc.id]?.isStrained == false)
        // Nor what this Mac sent there.
        _ = all.take(try request("x"))
        for _ in 0..<3 { all.learn(pc.id, load: busy) }
        #expect(all.reports[pc.id]?.isStrained == false)
        // Short of memory, it is slow whatever it does.
        for _ in 0..<2 { all.learn(pc.id, load: MacLoad(memory: 36, used: 36, pressure: .critical), isWorking: true) }
        #expect(all.reports[pc.id]?.isStrained == true)
        // It tells nothing any more.
        all.learn(pc.id, load: nil)
        #expect(all.reports[pc.id]?.isStrained == false && all.reports[pc.id]?.load == nil)
    }

    @Test func followsTheRuleOfTheUser() throws {
        let one = member("one"), two = member("two"), all = fleet(here: nil, [(one, large), (two, large)])
        all.learn(one.id, Pace(read: 0.01, write: 0.1)); all.learn(two.id, Pace(read: 0.0003, write: 0.005))
        func places(_ rule: Fleet.Rule, _ tag: String) throws -> [Fleet.Member?] {
            all.follow(rule)
            return try (0..<4).map { let asked = try request("\(tag) \($0)"), got = all.take(asked)?.member; all.leave(got?.id ?? "", asked, .served); return got }
        }
        #expect(try places(.fastest, "a") == [two, two, two, two])
        #expect(try places(.order, "b") == [one, one, one, one])
        #expect(Set(try places(.turns, "c").compactMap(\.?.id).prefix(2)).count == 2)
        // What was read stays where it is, whoever is next.
        let talk = try request("talk"), first = all.take(talk)?.member
        all.leave(first?.id ?? "", talk, .served)
        #expect(all.take(talk)?.member == first)
    }

    @Test func namesEachComputer() async throws {
        #expect(Fleet.name("Mac d'Éloïse (bureau)", beside: []) == "kanonotan/mac-d-eloise-bureau" && Fleet.name("日本", beside: []) == "kanonotan/computer")
        #expect(Fleet.name("PC", beside: ["kanonotan/pc", "kanonotan/pc-2"]) == "kanonotan/pc-3")
        let server = try FakeServer(from: 25_300, reply: reply(200, "{}")), pc = member("pc", port: server.port), mac = member("mac")
        let all = fleet(here: nil, [(mac, large), (pc, small)])
        all.name([(mac.id, "Mac"), (pc.id, "My PC")])
        #expect(all.wish("kanonotan") == .any && all.wish("gpt-5") == .any && all.wish("Kanonotan/My-PC") == .one(pc.id) && all.wish("kanonotan/x") == .unknown)
        let port = try #require(Relay.freePort(from: 25_350)), relay = try Relay(port: port, reach: .fleet(all), target: 0)
        defer { relay.stop() }
        #expect(try await ask(port, "/v1/chat/completions", body("hi", model: "kanonotan/my-pc")).1 == 200)
        #expect(server.requests.count == 1 && server.requests[0].contains("\"muse\""))
        #expect(try await ask(port, "/v1/chat/completions", body("hi", model: "kanonotan/x")).1 == 404)
        // That one only, even if another could.
        #expect(try await ask(port, "/v1/chat/completions", body("hi", model: "kanonotan/mac")).1 == 503)
        #expect(server.requests.count == 1)
        all.learn(mac.id, large, nil)
        let list = try await ask(port, "/v1/models", nil).0
        #expect(list.contains("\"kanonotan\"") && list.contains("kanonotan/mac") && list.contains("kanonotan/my-pc"))
        // Another Kanonotan that reads this list does not take one of these for the model.
        #expect(NodeHealth.kanonotan(Data(list.utf8))?.title == nil)
        let command = try #require(Agent.opencode.directCommand(port: 1, context: 200_000, others: all.open))
        #expect(command.contains("kanonotan/my-pc") && command.contains("8192"))
    }

    @Test func keepsOneForThoseThatNameIt() async throws {
        let server = try FakeServer(from: 25_400, reply: reply(200, "{}")), pc = member("pc", port: server.port), mac = member("mac")
        for rule in Fleet.Rule.allCases {
            let all = fleet(here: small, [(pc, large), (mac, small)])
            all.follow(rule)
            // The quickest, the first and the longest: it would get them all.
            all.learn(pc.id, Pace(read: 0.000_1, write: 0.001))
            #expect(all.take(try request("before \(rule)"))?.member == pc && all.context == 200_000)
            all.reserve([pc.id])
            #expect(all.context == 8_192)
            for count in 0..<6 { #expect(all.take(try request("\(rule) \(count)"))?.member != pc) }
            // Nor one that is too long for the others, nor the next of a conversation it had.
            #expect(all.take(try request(String(repeating: "word ", count: 20_000)))?.member != pc)
            #expect(all.take(try request("before \(rule)"))?.member != pc)
            #expect(all.take(try request("named \(rule)"), only: pc.id)?.member == pc)
            // What was known of it stays.
            #expect(all.reports[pc.id]?.pace != nil)
        }
        let all = fleet(here: nil, [(pc, large)])
        all.name([(pc.id, "PC")])
        all.reserve([pc.id, Fleet.Member.here])
        let port = try #require(Relay.freePort(from: 25_450)), relay = try Relay(port: port, reach: .fleet(all), target: 0)
        defer { relay.stop() }
        #expect(try await ask(port, "/v1/chat/completions", body("hi")).1 == 503 && server.requests.isEmpty)
        #expect(try await ask(port, "/v1/chat/completions", body("hi", model: "kanonotan/pc")).1 == 200)
        #expect(all.open.map(\.name) == ["kanonotan/pc"])
        // Another Mac that passes a request on has chosen already.
        all.setHere(small)
        #expect(all.take(try request("passed on"), onlyHere: true)?.member.isHere == true)
    }

    @Test func fearsTheUnmeasured() throws {
        let slow = member("slow"), mini = member("mini"), other = member("other"), hidden = NodeHealth(model: "m", context: nil)
        let all = fleet(here: nil, [(slow, small), (mini, large)])
        let talk = try request("talk " + String(repeating: "word ", count: 500))
        // It began there, when nobody was measured.
        #expect(all.take(talk)?.member == slow)
        all.leave(slow.id, talk, .served)
        all.learn(mini.id, Pace(read: 0.003, write: 0.02))
        #expect(all.reports[slow.id]?.isUnmeasured == true && all.take(talk)?.member == mini)
        // Busy, the other one is still sooner.
        #expect(all.take(try request("next"))?.member == mini)
        // It is better than nothing.
        #expect(all.take(talk, except: [mini.id])?.member == slow)
        // One that hides its context is never measured: the order of the user tells.
        let some = fleet(here: nil, [(other, hidden), (mini, large)])
        some.learn(mini.id, Pace(read: 0.003, write: 0.02))
        #expect(some.reports[other.id]?.isUnmeasured == false && some.take(talk)?.member == other)
        // After three failures, another try much later.
        var failed = Fleet.Report()
        (failed.health, failed.attempts, failed.measuredAt) = (small, 3, .now)
        #expect(!failed.needsMeasure(at: .now + .seconds(60)) && failed.needsMeasure(at: .now + .seconds(2_000)))
    }

    @Test func staysWhereItIsReadUnlessFarSooner() throws {
        let one = member("one"), two = member("two"), all = fleet(here: nil, [(one, large), (two, large)])
        for (id, pace) in [(one.id, Pace(read: 0.003, write: 0.01)), (two.id, Pace(read: 0.0025, write: 0.008))] { all.learn(id, pace) }
        let talk = try request("talk " + String(repeating: "word ", count: 2_000))
        // A little faster is not enough against the order of the user, nor to read all again.
        #expect(all.take(talk)?.member == one)
        all.leave(one.id, talk, .served)
        #expect(all.take(talk)?.member == one)
        all.leave(one.id, talk, .served)
        // Another model there: what was measured no longer holds.
        all.learn(one.id, NodeHealth(model: "other", context: 200_000), nil)
        #expect(all.reports[one.id]?.pace == nil && all.reports[two.id]?.pace != nil)
        // Nor for another model under the same name, as another Kanonotan has.
        var renamed = large
        renamed.title = "org/other"
        all.learn(two.id, renamed, nil)
        #expect(all.reports[two.id]?.pace == nil)
        // Away and back with the same one, it still does.
        all.learn(two.id, nil, .unreachable)
        #expect(all.reports[two.id]?.pace == nil)
        all.learn(two.id, large, nil)
        #expect(all.reports[two.id]?.pace != nil)
    }

    @Test func measuresEachOnceWhenIdle() async throws {
        let usage = #"{"choices":[],"usage":{"prompt_tokens":1000,"completion_tokens":40}}"#
        let server = try FakeServer(from: 24_700, reply: reply(200, usage)), broken = try FakeServer(from: 24_750, reply: reply(500, "{}"))
        let pc = member("pc", port: server.port), bad = member("bad", port: broken.port)
        let all = fleet(here: nil, [(pc, large), (bad, large)])
        all.measure()
        for _ in 0..<100 where all.reports[pc.id]?.pace == nil || broken.requests.isEmpty || all.reports[bad.id]?.isMeasuring != false { try await Task.sleep(for: .milliseconds(20)) }
        let pace = try #require(all.reports[pc.id]?.pace)
        #expect(pace.read > 0 && pace.write > pace.read && all.reports[bad.id]?.pace == nil)
        // The first one only brings the model back into memory.
        #expect(server.requests.count == 3 && server.requests[0].contains("\"model\":\"kanonotan\""))
        all.measure()
        // Much later, it is left alone if nobody uses it, and measured again if somebody does.
        all.measure(at: .now + .seconds(3_000))
        try await Task.sleep(for: .milliseconds(200))
        #expect(server.requests.count == 3)
        let hello = try request("hello")
        #expect(all.take(hello)?.member == pc)
        all.leave(pc.id, hello, .served)
        all.measure(at: .now + .seconds(60))
        #expect(all.reports[pc.id]?.isMeasuring == false)
        let report = try #require(all.reports[pc.id]), then = try #require(report.measuredAt)
        #expect(!report.needsMeasure(at: then + .seconds(1_700)) && !report.needsMeasure(at: then + .seconds(3_000)))
        var busy = report
        busy.servedAt = then + .seconds(1_900)
        #expect(busy.needsMeasure(at: then + .seconds(1_950)))
    }

    /// As `kanonotan-load.ps1` answers.
    @Test func readsTheLoadOfAPC() async throws {
        func load(_ start: Int, _ status: Int, _ body: String) async throws -> (MacLoad?, [String]) {
            let server = try FakeServer(from: start, reply: reply(status, body))
            return (await Node.load(of: member("pc", port: server.port)), server.requests)
        }
        let (busy, asked) = try await load(24_800, 200, #"{"memory":34359738368,"used":17179869184,"pressure":1,"processor":0.12,"graphics":0.97}"#)
        #expect(busy == MacLoad(memory: 34_359_738_368, used: 17_179_869_184, processor: 0.12, graphics: 0.97))
        #expect(asked.count == 1 && asked[0].hasPrefix("GET /load HTTP/1.1") && !asked[0].contains("Authorization"))
        // A card that tells nothing is not counted.
        #expect(try await load(24_820, 200, #"{"memory":8,"used":4,"pressure":2}"#).0 == MacLoad(memory: 8, used: 4, pressure: .high))
        #expect(try await load(24_840, 200, "<html>").0 == nil)
        #expect(try await load(24_860, 404, #"{"memory":8,"used":4,"pressure":1}"#).0 == nil)
        // One kept by an earlier version has no such choice.
        let old = try JSONDecoder().decode(Node.self, from: Data(#"{"id":"6F1B2C3D-0000-4000-8000-000000000001","name":"pc","host":"10.0.0.2","port":1234,"isOn":true}"#.utf8))
        #expect(old.tellsLoad == nil)
    }

    /// Listens on this Mac and hands each connection to `serve`, which closes it.
    private func listening(from start: Int, _ serve: @escaping @Sendable (Int32) -> Void) throws -> Int {
        let port = try #require(Relay.freePort(from: start)), listener = socket(AF_INET, SOCK_STREAM, 0)
        var yes: Int32 = 1
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &yes, 4)
        try #require(Relay.withAddress(INADDR_LOOPBACK, port) { bind(listener, $0, $1) } == 0 && listen(listener, 8) == 0)
        Thread.detachNewThread { while case let one = accept(listener, nil, nil), one >= 0 { Thread.detachNewThread { serve(one) } } }
        return port
    }

    /// The address seen is then that of the proxy, private, while the text leaves for the Internet.
    @Test func sendsNothingInClearThroughAProxy() throws {
        let asked = Mutex(0)
        let port = try listening(from: 25_100) { client in
            defer { close(client) }
            var buffer = [UInt8](repeating: 0, count: 512)
            guard recv(client, &buffer, 512, 0) > 0, send(client, [UInt8(5), 0], 2, 0) == 2, recv(client, &buffer, 512, 0) > 0 else { return }
            asked.withLock { $0 += 1 }
            send(client, [UInt8(5), 0, 0, 1, 0, 0, 0, 0, 0, 0], 10, 0)
            while recv(client, &buffer, 512, 0) > 0 {}
        }
        let context = NWParameters.PrivacyContext(description: "test")
        context.proxyConfigurations = [ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: try #require(NWEndpoint.Port(rawValue: UInt16(port)))))]
        let far = Fleet.Member(Node(name: "far", host: "203.0.113.5", port: 1234), key: nil)
        #expect(Wire.open(far, seconds: 2, context: context) == nil)
        #expect(asked.withLock { $0 } <= 1)
    }

    /// A computer whose server is stuck takes the start of a request, then nothing.
    @Test func leavesAComputerThatTakesNothingMore() throws {
        let isOver = DispatchSemaphore(value: 0), canClose = DispatchSemaphore(value: 0)
        let port = try listening(from: 25_200) { client in canClose.wait(); close(client) }
        defer { canClose.signal() }
        let connection = NWConnection(host: "127.0.0.1", port: try #require(NWEndpoint.Port(rawValue: UInt16(port))), using: .tcp)
        try #require(SecureDoor.greet(connection))
        var ends: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        for end in ends { Relay.prepare(end) }
        let (client, door) = (ends[0], ends[1])
        Thread.detachNewThread { SecureDoor.carry(connection, door, untilLeft: true); isOver.signal() }
        Thread.detachNewThread { _ = Relay.write(Data(count: 30_000_000), to: client) }
        #expect(isOver.wait(timeout: .now() + 1) == .timedOut)
        shutdown(client, SHUT_RDWR)
        #expect(isOver.wait(timeout: .now() + 5) == .success)
        close(client)
    }

    @Test func keepsToWhatItKnows() throws {
        let one = member("one"), two = member("two"), all = fleet(here: nil, [(one, large), (two, large)])
        for id in [one.id, two.id] { all.learn(id, Pace(read: 0.01, write: 0.01)) }
        let text = body("talk " + String(repeating: "word ", count: 2_000)), talk = try #require(FleetRequest(Data(text.utf8)))
        #expect(all.take(talk)?.member == one)
        all.leave(one.id, talk, .served)
        // Only counted elsewhere, the conversation stays where it was read.
        let count = try #require(FleetRequest(Data(text.utf8), path: "/v1/messages/count_tokens"))
        #expect(all.take(count, except: [one.id])?.member == two)
        all.leave(two.id, count, .served)
        #expect(all.take(talk)?.member == one)
        // No limit, as some apps say it, is no time saved.
        let free = try #require(FleetRequest(Data(#"{"messages":[{"role":"user","content":"Hi"}],"max_tokens":-1}"#.utf8)))
        #expect(free.seconds(Pace(read: 0.01, write: 0.01), large, Fleet.Report(), hasRoom: true, isKnown: false) > 1)
        // Another computer under the same name: its speed is unknown.
        let node = Node(name: "moved", host: "10.0.0.1", port: 1)
        var moved = node
        moved.host = "10.0.0.2"
        let first = Fleet.Member(node, key: nil), second = Fleet.Member(moved, key: nil), other = fleet(here: nil, [(first, large)])
        other.learn(first.id, Pace(read: 1, write: 1))
        other.set([second])
        other.learn(second.id, large, nil)
        #expect(other.reports[second.id]?.pace == nil)
        #expect(Wire.answer(in: Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n7fffffffffffffff\r\nab".utf8), isOver: true) == nil)
    }

    @Test func tellsAgentsThatBeginAlikeApart() throws {
        func ask(_ rules: String, _ more: String = "") throws -> FleetRequest {
            try #require(FleetRequest(Data(#"{"system":[{"type":"text","text":"\#(rules)"}],"messages":[{"role":"user","content":"Go"}\#(more)]}"#.utf8)))
        }
        let pc = member("pc"), all = fleet(here: large, [(pc, small)]), answered = #",{"role":"assistant","content":"x"},{"role":"user","content":"y"}"#
        let (a, b, c) = (try ask("a"), try ask("b"), try ask("c"))
        #expect(all.take(a)?.member == pc && all.take(b)?.member == pc && all.take(c)?.member.isHere == true)
        let (nextA, nextC, changed) = (try ask("a", answered), try ask("c", answered), try ask("changed", answered))
        #expect(all.take(nextA)?.member == pc && all.take(nextC)?.member.isHere == true)
        // Instructions that change on the way: the first message still tells, here of the latest that began so.
        #expect(all.take(changed)?.member.isHere == true)
        let (one, two) = (try ask("x-anthropic-billing-header: cch=1;\\nBe brief"), try ask("x-anthropic-billing-header: cch=2;\\nBe brief"))
        #expect(one.names == two.names && one.names != a.names)
    }

    @Test func sharedContextCountsWhatRuns() throws {
        let pc = member("pc"), all = fleet(here: large, [(pc, small)])
        let half = try request(String(repeating: "word ", count: 2_400))
        #expect(half.fits(small) && !half.fits(small, beside: half.tokens))
        #expect(all.take(half)?.member == pc)
        #expect(all.take(try request("b" + String(repeating: "word ", count: 2_400)))?.member.isHere == true)
    }

    @Test func leavesALostComputerAlone() throws {
        let pc = member("pc"), all = fleet(here: nil, [(pc, small)]), one = try request("a")
        #expect(all.take(one)?.member == pc)
        all.leave(pc.id, one, .lost(.unreachable))
        #expect(all.take(one) == nil && all.reports[pc.id]?.problem == .unreachable && all.reports[pc.id]?.missed == 1)
        all.setHere(large)
        #expect(all.take(one)?.member.isHere == true)
    }

    @Test func changesOnlyTheNameOfTheModel() throws {
        let text = #"{ "tools":[{"model":"x"}], "a":"\"model\":", "model" : "kano\"n" ,"messages":[{"role":"user","content":"é"}] }"#
        let one = try #require(FleetRequest(Data(text.utf8)))
        #expect(String(decoding: one.body(for: "org/m"), as: UTF8.self) == text.replacing(#""kano\"n""#, with: #""org/m""#))
        let none = try #require(FleetRequest(Data(#"{"messages":[]}"#.utf8))), empty = try #require(FleetRequest(Data("{}".utf8)))
        #expect(String(decoding: none.body(for: "m"), as: UTF8.self) == #"{"model":"m","messages":[]}"#)
        #expect(String(decoding: empty.body(for: "m"), as: UTF8.self) == #"{"model":"m"}"#)
        #expect(FleetRequest(Data("no".utf8)) == nil)
    }

    @Test func readsWhatServersTell() throws {
        let studio = Data(#"{"models":[{"type":"llm","key":"q","loaded_instances":[]},{"type":"llm","key":"m","loaded_instances":[{"id":"m:2","config":{"context_length":32000,"parallel":4}}]},{"type":"embedding","key":"e","loaded_instances":[]}]}"#.utf8)
        #expect(NodeHealth.studio(studio, wanted: nil) == NodeHealth(model: "m:2", context: 32_000, slots: 4, sharesContext: true))
        #expect(NodeHealth.studio(studio, wanted: "m")?.model == "m:2")
        #expect(NodeHealth.studio(studio, wanted: "q") == NodeHealth(model: "q", context: nil))
        #expect(NodeHealth.studio(studio, wanted: "e") == nil)
        let splash = Data(#"{"data":[{"id":"kanonotan","owned_by":"splash","context_length":262144},{"id":"org/m"}]}"#.utf8)
        #expect(NodeHealth.kanonotan(splash) == NodeHealth(model: "kanonotan", context: 262_144, title: "org/m"))
        let other = Data(#"{"data":[{"id":"a"},{"id":"b"}]}"#.utf8)
        #expect(NodeHealth.kanonotan(other) == nil && NodeHealth.other(other, wanted: "b")?.model == "b" && NodeHealth.other(other, wanted: "c") == nil)
        let llama = Data(#"{"data":[{"id":"a","meta":{"n_ctx":65536}},{"id":"b","max_model_len":4096},{"id":"c","meta":{"n_ctx":0}}]}"#.utf8)
        #expect(NodeHealth.other(llama, wanted: nil)?.context == 65_536 && NodeHealth.other(llama, wanted: "b")?.context == 4_096)
        #expect(NodeHealth.other(llama, wanted: "c") == NodeHealth(model: "c", context: nil))
    }

    @Test func readsAddressesAndAnswers() {
        #expect(Node.place(in: " 100.90.1.2:1235 ").map { $0.host == "100.90.1.2" && $0.port == 1235 && !$0.isSecure } == true)
        #expect(Node.place(in: "https://mac.local:8010/v1").map { $0.host == "mac.local" && $0.port == 8010 && $0.isSecure } == true)
        #expect(Node.place(in: "pc")?.port == nil && Node.place(in: "") == nil && Node.place(in: "ftp://x") == nil && Node.place(in: "a b") == nil && Node.place(in: "u:p@h:1") == nil)
        let pieces = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2;x=1\r\nde\r\n0\r\n\r\n".utf8)
        #expect(Wire.answer(in: pieces, isOver: false).map { $0.status == 200 && $0.body == Data("abcde".utf8) } == true)
        #expect(Wire.answer(in: pieces.dropLast(9), isOver: false) == nil)
    }

    @Test func passesRequestsOnWithTheirOwnKeyAndModel() async throws {
        let server = try FakeServer(from: 23_600, reply: reply(200, #"{"ok":1}"#))
        let pc = member("pc", port: server.port, key: "secret"), port = try #require(Relay.freePort(from: 23_700))
        let all = fleet(here: nil, [(pc, small)]), relay = try Relay(port: port, reach: .fleet(all), target: 0)
        defer { relay.stop() }
        let (answer, status) = try await ask(port, "/v1/chat/completions", body("hello"), headers: ["Authorization": "Bearer local", "X-Api-Key": "local", "User-Agent": "Hermes/1"])
        #expect(status == 200 && answer == #"{"ok":1}"#)
        let got = try #require(server.requests.first)
        #expect(got.hasPrefix("POST /v1/chat/completions HTTP/1.1\r\n") && got.contains("Authorization: Bearer secret\r\n") && got.contains("User-Agent: Hermes/1\r\n"))
        #expect(!got.contains("local\r\n") && got.contains("X-Kanonotan-Hop: 1\r\n") && got.hasSuffix(body("hello", model: "muse")))
        await settle(all)
        #expect(all.reports[pc.id]?.served == 1 && all.reports[pc.id]?.running == 0)
        let (list, _) = try await ask(port, "/v1/models", nil)
        #expect(NodeHealth.kanonotan(Data(list.utf8))?.context == 8_192)
        #expect(try await ask(port, "/v1/embeddings", "{}").1 == 404)
        #expect(try await ask(port, "/v1/chat/completions", body("x"), headers: ["Origin": "https://example.com"]).1 == 403)
        // One that another Kanonotan passed on goes no further.
        #expect(try await ask(port, "/v1/chat/completions", body("x"), headers: ["X-Kanonotan-Hop": "1"]).1 == 503)
        #expect(server.requests.count == 1)
    }

    /// A PC tells nothing of its requests: what passes through this Mac does.
    @Test func keepsTheFiguresOfWhatItPassesOn() async throws {
        let events = ["{\"choices\":[{\"delta\":{\"content\":\"secret\"}}]}", "{\"choices\":[{\"delta\":{\"content\":\" words\"}}]}",
                      "{\"choices\":[],\"usage\":{\"prompt_tokens\":50,\"completion_tokens\":7,\"prompt_tokens_details\":{\"cached_tokens\":20}}}", "[DONE]"]
        let server = try FakeServer(from: 24_900, reply: ["HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" + events.map { "data: \($0)\n\n" }.joined()])
        let pc = member("pc", port: server.port), port = try #require(Relay.freePort(from: 24_950))
        let all = fleet(here: nil, [(pc, small)]), relay = try Relay(port: port, reach: .fleet(all), target: 0)
        defer { relay.stop() }
        #expect(try await ask(port, body: "hello") == 200)
        await settle(all)
        let entry = try #require(all.log.entries(of: pc.id).first)
        #expect(entry.step == .done && entry.prompt == 50 && entry.cached == 20 && entry.written == 7 && entry.wait != nil)
        #expect(all.log.totals(of: pc.id) == .init(read: 50, cached: 20, written: 7) && all.log.entries(of: "other").isEmpty)
        #expect(all.log.paces(of: pc.id, at: .now + 2).reduce(0) { $0 + $1.writing } == 2 && all.log.paces(of: pc.id, at: .now + 90).isEmpty)
    }

    /// An agent that leaves with the whole answer did not cancel it; one that refuses or never answers counts for what it did.
    @Test func tellsHowPassedRequestsEnd() {
        let log = FleetLog(), head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n", word = "data: {\"choices\":[{\"delta\":{\"content\":\"a\"}}]}\n\n"
        let ends: [(String, FleetLog.End, RequestJournal.Entry.Step?)] = [(head + word + "data: [DONE]\n\n", .cancelled, .done), (head + word, .cancelled, .cancelled), ("HTTP/1.1 500 X\r\n\r\n{}", .failed(500), .failed("HTTP 500")), ("", .unreachable, nil)]
        for (data, end, step) in ends {
            let id = log.begin("pc")
            #expect(log.entries(of: "pc").last?.step == .reading)
            log.received(Data(data.utf8), id)
            log.end(id, end)
            #expect(log.entries(of: "pc").last { $0.id == id }?.step == step)
        }
        for _ in 0...FleetLog.limit { log.end(log.begin("pc"), .done) }
        #expect(log.entries(of: "pc").count == FleetLog.limit)
    }

    @Test func givesTheRequestToAnotherWhenOneFails() async throws {
        let good = try FakeServer(from: 23_800, reply: reply(200, "{}"))
        for (bad, problem) in [(reply(503, "{}"), Fleet.Problem.noModel), (reply(401, "{}"), .refusedKey), ([""], .unreachable)] {
            let server = try FakeServer(from: 23_850, reply: bad), pc = member("pc", port: server.port)
            let all = fleet(here: large, [(pc, small)], herePort: good.port), port = try #require(Relay.freePort(from: 23_900))
            let relay = try Relay(port: port, reach: .fleet(all), target: 0)
            defer { relay.stop() }
            #expect(try await ask(port, body: "a") == 200)
            await settle(all)
            #expect(all.reports[pc.id]?.problem == problem && all.reports[pc.id]?.missed == 1 && all.reports[Fleet.Member.here]?.served == 1)
        }
        // Nobody listens there at all.
        let gone = member("gone", port: try #require(Relay.freePort(from: 23_950))), all = fleet(here: large, [(gone, small)], herePort: good.port)
        let port = try #require(Relay.freePort(from: 23_900)), relay = try Relay(port: port, reach: .fleet(all), target: 0)
        defer { relay.stop() }
        #expect(try await ask(port, body: "a") == 200 && all.reports[gone.id]?.problem == .unreachable)
    }

    @Test func triesMoreContextButKeepsARealRefusal() async throws {
        let good = try FakeServer(from: 24_000, reply: reply(200, "{}"))
        func run(_ words: String) async throws -> (Int, Int) {
            let server = try FakeServer(from: 24_050, reply: reply(400, words)), before = good.requests.count
            let all = fleet(here: large, [(member("pc", port: server.port), small)], herePort: good.port), port = try #require(Relay.freePort(from: 24_100))
            let relay = try Relay(port: port, reach: .fleet(all), target: 0)
            defer { relay.stop() }
            return (try await ask(port, body: "a"), good.requests.count - before)
        }
        #expect(try await run(#"{"error":"the prompt exceeds the context length"}"#) == (200, 1))
        #expect(try await run(#"{"error":"bad role"}"#) == (400, 0))
    }

    @Test func stopsTheComputerWhenTheClientLeaves() async throws {
        let events = (0..<100).map { "data: {\"n\":\($0)}\n\n" }
        let server = try FakeServer(from: 24_200, reply: ["HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"] + events, isSlow: true)
        let pc = member("pc", port: server.port), all = fleet(here: nil, [(pc, small)]), port = try #require(Relay.freePort(from: 24_300))
        let relay = try Relay(port: port, reach: .fleet(all), target: 0)
        defer { relay.stop() }
        let client = try #require(Relay.connectHere(port)), text = body("a")
        #expect(Relay.write(Data("POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Length: \(text.utf8.count)\r\n\r\n\(text)".utf8), to: client))
        #expect(Relay.read(client) != nil)
        close(client)
        for _ in 0..<60 where server.departures == 0 || all.reports[pc.id]?.running != 0 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(server.departures == 1)
        #expect(all.reports[pc.id]?.running == 0)
    }

    /// Two instances of Kanonotan, encrypted: the second one's network access is a computer of the first one's fleet.
    @Test func reachesAnotherKanonotanEncrypted() async throws {
        let list = #"{"data":[{"id":"kanonotan","owned_by":"splash","context_length":50000}]}"#
        let engine = try FakeServer(from: 24_400, reply: reply(200, list)), door = try #require(Relay.freePort(from: 24_500))
        let authority = try PrivateAuthority(), identity = try authority.identity(addresses: ["127.0.0.1"], names: [])
        let other = try Relay(port: door, reach: .network(key: "k", identity: identity), target: engine.port)
        defer { other.stop() }
        func look(_ key: String, _ certificate: String?) async -> Fleet.Report? {
            let node = Node(name: "m5", host: "127.0.0.1", port: door, certificate: certificate), fleet = Fleet()
            fleet.set([Fleet.Member(node, key: key)])
            await fleet.refresh()
            return fleet.reports[node.id.uuidString]
        }
        #expect(await look("k", authority.pem)?.health == NodeHealth(model: "kanonotan", context: 50_000))
        #expect(await look("wrong", authority.pem)?.problem == .refusedKey)
        // Another authority, or none: nothing is sent.
        #expect(await look("k", try PrivateAuthority().pem)?.problem == .unreachable)
        #expect(await look("k", nil)?.problem == .unreachable)
        #expect(engine.requests.count == 1)
    }

    /// What a server tells is kept to what can be added up: these figures once stopped the app.
    @Test func bearsFiguresThatNoServerCouldTell() {
        let most = Int64.max
        for usage in [#"{"input_tokens":\#(most),"cache_read_input_tokens":\#(most),"cache_creation_input_tokens":1,"output_tokens":\#(most)}"#,
                      #"{"prompt_tokens":\#(most),"completion_tokens":\#(most),"prompt_tokens_details":{"cached_tokens":\#(most)}}"#,
                      #"{"prompt_tokens":-5,"completion_tokens":-5,"prompt_tokens_details":{"cached_tokens":-5}}"#, #"{"prompt_tokens":1,"completion_tokens":1e300,"prompt_tokens_details":{"cached_tokens":900}}"#] {
            let log = FleetLog()
            for _ in 0..<3 {
                let id = log.begin("pc")
                log.received(Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{\"usage\":\(usage)}".utf8), id)
                log.end(id, .done)
            }
            for entry in log.entries(of: "pc") { #expect(entry.step == .done && entry.prompt >= 0 && entry.written >= 0 && (0...entry.prompt).contains(entry.cached ?? 0)) }
            let totals = log.totals(of: "pc")
            #expect(totals.read >= 0 && totals.written >= 0 && (0...totals.read).contains(totals.cached))
        }
    }

    /// Done is what reached its end.
    @Test func tellsAnswersThatBrokeOff() {
        let stream = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n", whole = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n"
        let word = "data: {\"choices\":[{\"delta\":{\"content\":\"a\"}}]}\n\n"
        for (data, step) in [(stream + word, RequestJournal.Entry.Step.failed("")), (stream + word + "data: [DONE]\n\n", .done), (stream + "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n", .done),
                             (stream + word + "data:[DONE]\n\n", .done), ("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n2e\r\n" + word + "\r\ne\r\ndata: [DONE]\n\n\r\n0\r\n\r\n", .done),
                             (stream + "data: {\"type\":\"message_stop\"}\n\n", .done), (stream + "data: {\"type\":\"response.incomplete\"}\n\n", .done),
                             (stream + word + "data: {\"error\":{\"message\":\"secret\"}}\n\ndata: [DONE]\n\n", .failed("")), (whole + "{\"error\":{\"message\":\"secret\"}}", .failed("")), (whole + "{}", .done)] {
            let log = FleetLog(), id = log.begin("pc")
            log.received(Data(data.utf8), id)
            log.end(id, .done)
            #expect(log.entries(of: "pc").first?.step == step, "\(data)")
        }
    }

    @Test func stopsReadingWhatNeverEnds() {
        let log = FleetLog(), id = log.begin("pc"), part = Data(repeating: 0x61, count: 1 << 20)
        log.received(Data("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n".utf8), id)
        for _ in 0...(ReplyReader.limit >> 20) { log.received(part, id) }
        log.received(Data("\ndata: {\"choices\":[{\"delta\":{\"content\":\"a\"}}]}\n\n".utf8), id)
        log.end(id, .done)
        #expect(log.entries(of: "pc").first?.step == .done && log.entries(of: "pc").first?.written == 0)
    }

    /// The other Macs of a swarm do not ask its PCs: the primary one tells of them, without a text and on its own clock.
    @Test func tellsTheOthersOfItsPCs() throws {
        let node = Node(name: String(repeating: "n", count: 300), host: "127.0.0.1", port: 1), id = node.id.uuidString, all = fleet(here: nil, [(Fleet.Member(node, key: "secret key"), small)]), now = Date.now
        all.learn(id, load: MacLoad(memory: 9, used: 3))
        for (data, end) in [("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{\"choices\":[{\"message\":{\"content\":\"secret words\"}}],\"usage\":{\"prompt_tokens\":9,\"completion_tokens\":2}}", FleetLog.End.done), ("HTTP/1.1 500 X\r\n\r\n{}", .failed(500))] {
            let one = all.log.begin(id, at: now)
            all.log.received(Data(data.utf8), one, at: now)
            all.log.end(one, end)
        }
        let other = RequestDigest.Other(node, all.reports[id], log: all.log)
        let digest = RequestDigest(RequestJournal(), model: nil, load: MacLoad(memory: 1, used: 0), others: [other, other], now: now)
        let data = try JSONEncoder().encode(digest)
        #expect(!String(decoding: data, as: UTF8.self).contains("secret"))
        let got = try #require(try JSONDecoder().decode(RequestDigest.self, from: data).received(at: now + 100).others)
        #expect(got.count == 1 && got[0].id == node.id && got[0].name.count == 100 && got[0].isAnswering && got[0].model == "muse" && got[0].load == MacLoad(memory: 9, used: 3))
        #expect(got[0].entries.map(\.step) == [.done, .failed("")] && got[0].totals == .init(read: 9, cached: 0, written: 2))
        #expect(abs(got[0].entries[0].start.timeIntervalSince(now + 100)) < 0.01)
        // One that does not answer, and a version that tells of none.
        #expect(!RequestDigest.Other(node, nil, log: FleetLog()).isAnswering)
        var old = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        old["others"] = nil
        #expect(try JSONDecoder().decode(RequestDigest.self, from: JSONSerialization.data(withJSONObject: old)).received().others == nil)
    }

    @Test func takesNothingForGrantedInADigest() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000), most = Int64.max
        func entry(_ id: Int, _ change: (inout RequestJournal.Entry) -> Void = { _ in }) -> RequestJournal.Entry { var entry = RequestJournal.Entry(id: id, start: now); change(&entry); return entry }
        let entries = [entry(1) { ($0.prompt, $0.cached, $0.read, $0.written, $0.wait, $0.writingSpeed) = (1, most, most, .min, -4, 1e300) }, entry(1), entry(2) { $0.step = .failed("words of the prompt") }]
        // Backwards, and far more than a minute holds.
        let paces = (0..<4_000).map { RequestJournal.Pace(date: now - Double($0) / 100, reading: -1, writing: 1e9) }
        func json(_ value: some Encodable) throws -> Any { try JSONSerialization.jsonObject(with: JSONEncoder().encode(value), options: .fragmentsAllowed) }
        let message: [String: Any] = ["entries": try json(entries), "paces": try json(paces), "totals": ["read": 5, "cached": most, "written": Int64.min], "load": try json(MacLoad(memory: 9, used: 3)), "now": try json(now)]
        let got = try JSONDecoder().decode(RequestDigest.self, from: JSONSerialization.data(withJSONObject: message)).received(at: now + 100)
        #expect(got.entries.map(\.id) == [1, 2] && got.entries[1].step == .failed("") && got.entries[1].start == now + 100)
        let first = got.entries[0]
        #expect(first.cached == 1 && first.read == 1 << 50 && first.written == 0 && first.wait == 0 && first.writingSpeed == 1e6)
        #expect(got.totals == .init(read: 5, cached: 5, written: 0))
        #expect(got.paces.count <= 100 && got.paces.map(\.date) == got.paces.map(\.date).sorted() && got.paces.allSatisfy { $0.reading == 0 && $0.writing == 1e6 })
    }
}

private func ask(_ port: Int, body first: String) async throws -> Int { try await ask(port, "/v1/chat/completions", body(first)).1 }

/// The client has its whole answer an instant before it is counted.
private func settle(_ fleet: Fleet) async {
    for _ in 0..<100 where fleet.reports.values.contains(where: { $0.running > 0 }) { try? await Task.sleep(for: .milliseconds(20)) }
}
