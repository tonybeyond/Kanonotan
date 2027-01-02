import Foundation
import Synchronization
import Testing
@testable import KanonotanKit

/// LM Studio as its documents describe it: what is asked for and not loaded gets its usual 8,192 tokens.
private final class FakeStudio: Sendable {
    struct Held { var loaded: [String: Int] = [:]; var asked: [String] = []; var refuses: Set<String> = [] }
    let server: FakeServer
    private let box: Box

    init(from port: Int, _ loaded: [String: Int] = [:], refuses: Set<String> = []) throws {
        let box = Box(Held(loaded: loaded, refuses: refuses))
        server = try FakeServer(from: port, reply: []) { request in box.answer(request) }
        self.box = box
    }
    var loaded: [String: Int] { box.held.withLock { $0.loaded } }
    var asked: [String] { box.held.withLock { $0.asked } }

    private final class Box: Sendable {
        let held: Mutex<Held>
        init(_ start: Held) { held = Mutex(start) }

        func answer(_ request: String) -> [String] {
            func reply(_ body: String, _ status: Int = 200) -> [String] { ["HTTP/1.1 \(status) X\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"] }
            let path = request.split(separator: " ")[1], body = request.split(separator: "\r\n\r\n", maxSplits: 1).last.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
            return held.withLock { held in
                switch path {
                case "/v1/models": return reply(#"{"object":"list","data":[{"id":"small"},{"id":"large"}]}"#)
                case "/api/v1/models":
                    let all = [("small", 1_048_576), ("large", 262_144)].map { key, most in
                        let now = held.loaded[key].map { #"{"id":"\#(key)","config":{"context_length":\#($0),"parallel":4}}"# } ?? ""
                        return #"{"type":"llm","key":"\#(key)","display_name":"\#(key)","size_bytes":9,"max_context_length":\#(most),"loaded_instances":[\#(now)]}"#
                    }
                    return reply(#"{"models":[\#(all.joined(separator: ","))]}"#)
                case "/api/v1/models/unload":
                    guard let id = body["instance_id"] as? String, held.loaded.removeValue(forKey: id) != nil else { return reply("{}", 404) }
                    held.asked.append("unload \(id)")
                    return reply("{}")
                case "/api/v1/models/load":
                    guard let key = body["model"] as? String else { return reply("{}", 400) }
                    held.asked.append("load \(key) \(body["context_length"] as? Int ?? 0)")
                    guard !held.refuses.contains(key) else { return reply("{}", 500) }
                    held.loaded[key] = body["context_length"] as? Int ?? 8_192
                    return reply("{}")
                default:
                    guard let key = body["model"] as? String else { return reply("{}", 400) }
                    held.asked.append("question")
                    if held.loaded[key] == nil { held.loaded[key] = 8_192 }
                    return reply(#"{"ok":1}"#)
                }
            }
        }
    }
}

@Suite struct StudioTests {
    private let needs = StudioNeeds(graphics: 24 << 30, models: [
        "small": [32_768: 12 << 30, 65_536: 13 << 30, 131_072: 16 << 30, 262_144: 21 << 30],
        "middle": [32_768: 18 << 30, 65_536: 20 << 30, 131_072: 22_300 << 20],
        "large": [32_768: 22 << 30, 65_536: 25 << 30, 131_072: 32 << 30]])

    private func pc(_ studio: FakeStudio, model: String? = nil, contexts: [String: Int]? = nil) -> Fleet.Member {
        var node = Node(name: "PC", host: "127.0.0.1", port: studio.server.port, model: model)
        node.contexts = contexts
        return Fleet.Member(node, key: nil)
    }

    private func fleet(_ member: Fleet.Member) async -> Fleet {
        let fleet = Fleet()
        fleet.set([member])
        await fleet.refresh()
        return fleet
    }

    private func ask(_ port: Int) async throws -> Int {
        var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")), timeoutInterval: 10)
        (request.httpMethod, request.httpBody) = ("POST", Data(#"{"model":"kanonotan","messages":[{"role":"user","content":"hi"}]}"#.utf8))
        return (try await URLSession(configuration: .ephemeral).data(for: request).1 as? HTTPURLResponse)?.statusCode ?? 0
    }

    @Test func choosesTheContextThatSuitsAModel() {
        func model(_ key: String, _ maximum: Int?) -> StudioShelf.Model { .init(key: key, title: key, size: 1, maximum: maximum, loaded: []) }
        func suited(_ key: String, _ needs: StudioNeeds?, _ maximum: Int? = 1 << 20) -> Int { StudioShelf.suited(to: model(key, maximum), needs) }
        #expect(suited("small", needs) == 131_072 && suited("middle", needs) == 65_536 && suited("large", needs) == 32_768)
        // Nobody tells, or not of this one, or not of the card.
        #expect(suited("small", nil) == 32_768 && suited("other", needs) == 32_768 && suited("small", .init(graphics: nil, models: needs.models)) == 32_768)
        // No more than it was made for.
        #expect(suited("small", needs, 65_536) == 65_536 && suited("small", needs, 40_000) == 32_768 && suited("small", needs, 4_096) == 4_096 && suited("small", needs, nil) == 131_072)
        #expect(StudioShelf.contexts(of: model("x", 4_096)) == [4_096] && StudioShelf.contexts(of: model("x", 0)).count == 3 && StudioShelf.contexts(of: model("x", 262_144)).last == 262_144)
        #expect(needs.fits("large", 65_536) == false && needs.fits("large", 32_768) == true && needs.fits("x", 32_768) == nil)
    }

    @Test func readsWhatTheProgramTells() throws {
        func read(_ text: String) throws -> StudioNeeds { try JSONDecoder().decode(StudioNeeds.self, from: Data(text.utf8)) }
        #expect(try read(#"{"models":{"m":{"32768":5,"x":6,"-1":7,"65536":-8}},"graphics":9}"#) == StudioNeeds(graphics: 9, models: ["m": [32_768: 5]]))
        #expect(try read("{}") == StudioNeeds(graphics: nil, models: [:]))
        #expect(throws: (any Error).self) { try read(#"{"models":[1]}"#) }
        #expect(StudioShelf(Data("{}".utf8)) == nil && StudioShelf(Data(#"{"models":[{"type":"llm"},{"type":"embedding","key":"e"}]}"#.utf8))?.models == [])
    }

    /// The first request has the model loaded with its context, and those that come together have it loaded once.
    @Test func loadsTheWantedModelBeforeTheFirstRequest() async throws {
        for (contexts, context) in [(nil, 131_072), (["small": 65_536], 65_536)] as [([String: Int]?, Int)] {
            let studio = try FakeStudio(from: 29_100), member = pc(studio, model: "small", contexts: contexts), all = await fleet(member)
            all.learn(member.id, needs: needs)
            #expect(all.reports[member.id]?.health == NodeHealth(model: "small", context: nil) && all.reports[member.id]?.studio?.models.count == 2)
            let port = try #require(Relay.freePort(from: 29_150)), relay = try Relay(port: port, reach: .fleet(all), target: 0)
            defer { relay.stop() }
            let answers = try await withThrowingTaskGroup(of: Int.self) { group in
                for _ in 0..<4 { group.addTask { try await ask(port) } }
                return try await group.reduce(into: []) { $0.append($1) }
            }
            #expect(answers == [200, 200, 200, 200] && studio.loaded == ["small": context])
            #expect(studio.asked.filter { $0.hasPrefix("load") } == ["load small \(context)"] && studio.asked.first == "load small \(context)")
            #expect(all.reports[member.id]?.health?.context == context)
        }
    }

    /// The memory may not hold both, and somebody may use the other one.
    @Test func leavesTheOtherModelAlone() async throws {
        let studio = try FakeStudio(from: 29_200, ["large": 32_768]), all = await fleet(pc(studio, model: "small"))
        let port = try #require(Relay.freePort(from: 29_250)), relay = try Relay(port: port, reach: .fleet(all), target: 0)
        defer { relay.stop() }
        #expect(try await ask(port) == 200)
        #expect(studio.asked == ["question"] && studio.loaded["large"] == 32_768)
        // One that runs already keeps its context, until the user asks.
        let other = try FakeStudio(from: 29_300, ["small": 8_192]), some = await fleet(pc(other, model: "small"))
        let door = try #require(Relay.freePort(from: 29_350)), second = try Relay(port: door, reach: .fleet(some), target: 0)
        defer { second.stop() }
        #expect(try await ask(door) == 200)
        #expect(other.asked == ["question"] && other.loaded == ["small": 8_192])
    }

    @Test func changesTheModelWhenTheUserAsks() async throws {
        let studio = try FakeStudio(from: 29_400, ["small": 8_192], refuses: ["large"]), member = pc(studio), all = await fleet(member)
        #expect(all.reports[member.id]?.health?.context == 8_192)
        #expect(await all.load("small", context: 131_072, on: member.id) == .done)
        #expect(studio.asked == ["unload small", "load small 131072"])
        #expect(all.reports[member.id]?.health == NodeHealth(model: "small", context: 131_072, slots: 4, sharesContext: true) && all.reports[member.id]?.isLoading == false)
        // Refused, what ran before runs again as it was.
        #expect(await all.load("large", context: 32_768, on: member.id) == .refused)
        #expect(studio.loaded == ["small": 131_072] && all.reports[member.id]?.health?.context == 131_072)
        let count = studio.asked.count
        #expect(await all.load("none", context: 32_768, on: member.id) == .refused)
        #expect(await all.load("small", context: 32_768, on: "nobody") == .unreachable)
        // It answers somebody.
        let request = try #require(FleetRequest(Data("{}".utf8)))
        _ = all.take(request)
        #expect(await all.load("small", context: 32_768, on: member.id) == .working)
        #expect(studio.asked.count == count && studio.loaded == ["small": 131_072])
        #expect(await all.load("small", context: 65_536, on: member.id, evenIfWorking: true) == .done && studio.loaded == ["small": 65_536])
    }

    /// Between two models, nothing goes there, and what it tells does not count.
    @Test func sendsNothingWhileItLoads() async throws {
        let studio = try FakeStudio(from: 29_500, ["small": 8_192]), member = pc(studio), all = await fleet(member), request = try #require(FleetRequest(Data("{}".utf8)))
        guard case .held = all.hold(member.id, evenIfWorking: false) else { Issue.record("not held"); return }
        #expect(all.reports[member.id]?.isLoading == true)
        await all.refresh()
        #expect(all.reports[member.id]?.health == nil && all.take(request) == nil)
        all.free(member)
        #expect(all.reports[member.id]?.health?.context == 8_192 && all.take(request) != nil)
    }

    @Test func keepsTheContextsOfANode() throws {
        var node = Node(name: "PC", host: "h", port: 1)
        let old = try JSONEncoder().encode(node)
        #expect(!String(decoding: old, as: UTF8.self).contains("contexts"))
        #expect(try JSONDecoder().decode(Node.self, from: old) == node)
        node.contexts = ["m": 65_536]
        let kept = try JSONDecoder().decode(Node.self, from: JSONEncoder().encode(node))
        #expect(kept == node)
    }
}
