import Foundation
import Synchronization
import Testing
@testable import KanonotanKit

@Suite struct AgentServerTests {
    /// The server with what it wrote and what it sent.
    private final class Bench: Sendable {
        let lines = Mutex<[Data]>([]), sent = Mutex<[URLRequest]>([])

        func server(app: @escaping @Sendable (ControlRequest) async throws -> ControlReply = { _ in .port(8020) },
                    post: @escaping @Sendable (URLRequest) async throws -> (Data, Int) = { _ in (Data(#"{"choices":[{"message":{"content":"391"},"finish_reason":"stop"}]}"#.utf8), 200) }) -> AgentServer {
            AgentServer(version: "1", app: app, post: { request in self.sent.withLock { $0.append(request) }; return try await post(request) }, write: { line in self.lines.withLock { $0.append(line) } })
        }

        func message(_ id: Int) async throws -> [String: Any] {
            for _ in 0..<200 {
                for line in lines.withLock({ $0 }) { if let one = try JSONSerialization.jsonObject(with: line) as? [String: Any], one["id"] as? Int == id { return one } }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw CancellationError()
        }

        /// The text of a tool, and whether it is an error.
        func told(_ id: Int) async throws -> (text: String, isError: Bool) {
            let whole = try await message(id), result = try #require(whole["result"] as? [String: Any]), content = try #require(result["content"] as? [[String: Any]])
            return (try #require(content.first?["text"] as? String), try #require(result["isError"] as? Bool))
        }

        func body() throws -> [String: Any] {
            let data = try #require(sent.withLock { $0.last?.httpBody })
            return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
    }

    private func call(_ id: Int, _ tool: String, _ arguments: String = "{}") -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"\#(tool)","arguments":\#(arguments)}}"#.utf8) }

    @Test func greetsAndListsItsTools() async throws {
        let bench = Bench(), server = bench.server()
        server.take(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#.utf8))
        server.take(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        server.take(Data(#"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"1999-01-01"}}"#.utf8))
        server.take(Data(#"{"jsonrpc":"2.0","id":3,"method":"tools/list"}"#.utf8))
        server.take(Data(#"{"jsonrpc":"2.0","id":4,"method":"resources/list"}"#.utf8))
        server.take(Data("nonsense".utf8))
        #expect((try await bench.message(1)["result"] as? [String: Any])?["protocolVersion"] as? String == "2025-06-18")
        #expect((try await bench.message(2)["result"] as? [String: Any])?["protocolVersion"] as? String == AgentServer.versions[0])
        let listed = try await bench.message(3), tools = try #require((listed["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        #expect(tools.compactMap { $0["name"] as? String } == ["swarm_status", "ask"] && tools.allSatisfy { $0["inputSchema"] is [String: Any] })
        #expect((try await bench.message(4)["error"] as? [String: Any])?["code"] as? Int == -32601)
        // None for the notification, one for what is not JSON.
        #expect(bench.lines.withLock { $0.count } == 5 && bench.lines.withLock { $0.allSatisfy { !$0.contains(0x0A) } })
    }

    @Test func asksAComputer() async throws {
        let bench = Bench(), server = bench.server()
        server.take(call(1, "ask", #"{"prompt":"17 × 23?\nOnly the number.","computer":"Office-PC","system":"Be brief.","max_tokens":50}"#))
        #expect(try await bench.told(1) == ("391", false))
        #expect(bench.sent.withLock { $0.first?.url?.absoluteString } == "http://127.0.0.1:8020/v1/chat/completions")
        var body = try bench.body()
        #expect(body["model"] as? String == "kanonotan/office-pc" && body["max_tokens"] as? Int == 50 && (body["messages"] as? [[String: String]])?.map { $0["role"] } == ["system", "user"])
        server.take(call(2, "ask", #"{"prompt":"Hi"}"#))
        _ = try await bench.told(2)
        body = try bench.body()
        #expect(body["model"] as? String == "kanonotan" && body["max_tokens"] == nil)
        for (id, wrong) in [(3, "{}"), (4, #"{"prompt":"  "}"#), (5, #"{"prompt":"Hi","max_tokens":0}"#)] {
            server.take(call(id, "ask", wrong))
            #expect(try await bench.told(id).isError)
        }
        #expect(bench.sent.withLock { $0.count } == 2)
        server.take(call(6, "start_model"))
        #expect((try await bench.message(6)["error"] as? [String: Any])?["code"] as? Int == -32602)
    }

    @Test func tellsWhatWentWrong() async throws {
        var bench = Bench()
        bench.server(app: { _ in throw ControlSocket.Failure.noApp }).take(call(1, "swarm_status"))
        #expect(try await bench.told(1).text.contains("not open") == true)
        bench = Bench()
        bench.server(app: { _ in .refused("this Mac only answers another one") }).take(call(1, "ask", #"{"prompt":"Hi"}"#))
        #expect(try await bench.told(1) == ("this Mac only answers another one", true))
        bench = Bench()
        bench.server(post: { _ in (Data(#"{"error":{"message":"no computer has the name"}}"#.utf8), 404) }).take(call(1, "ask", #"{"prompt":"Hi","computer":"x"}"#))
        #expect(try await bench.told(1) == ("no computer has the name", true))
        bench = Bench()
        bench.server(post: { _ in (Data(#"{"choices":[{"message":{"content":""},"finish_reason":"length"}]}"#.utf8), 200) }).take(call(1, "ask", #"{"prompt":"Hi"}"#))
        #expect(try await bench.told(1).text.contains("max_tokens"))
    }

    @Test(.timeLimit(.minutes(1))) func dropsWhatIsCancelled() async throws {
        let bench = Bench(), isDropped = Mutex(false)
        let server = bench.server(post: { _ in
            do { try await Task.sleep(for: .seconds(50)) } catch { isDropped.withLock { $0 = true }; throw error }
            return (Data(), 200)
        })
        server.take(call(1, "ask", #"{"prompt":"Hi"}"#))
        while bench.sent.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(10)) }
        server.take(Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#.utf8))
        while !isDropped.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(bench.lines.withLock { $0.isEmpty })
    }

    @Test func tellsTheComputers() async throws {
        let shelf = SwarmShelf(models: [.init(key: "1", title: "a/b", size: 12_040_000_000, verdict: .comfortable), .init(key: "2", title: "c/d", size: 38_070_000_000, verdict: .tooLarge)],
                               step: .ready, title: "a/b", key: "1", update: SwarmUpdate(version: "1", build: 1, isAllowed: false, hasFeed: false))
        let computer = SwarmStatus.Computer(name: "kanonotan/mac", isThisMac: true, state: .ready, health: NodeHealth(model: "kanonotan", context: 65_536, title: "a/b"), pace: Pace(read: 0.01, write: 0.05),
                                            load: MacLoad(memory: 36 << 30, used: 26 << 30, processor: 0.256), running: 1, shelf: shelf)
        let status = SwarmStatus(isShared: true, computers: [computer, .init(name: "kanonotan/pc", isThisMac: false, state: .unreachable, health: nil)])
        #expect(try JSONDecoder().decode(ControlReply.self, from: JSONEncoder().encode(ControlReply.status(status))) == .status(status))
        let bench = Bench()
        bench.server(app: { $0.command == .status ? .status(status) : .refused("") }).take(call(1, "swarm_status"))
        let text = try await bench.told(1).text, object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let all = try #require(object["computers"] as? [[String: Any]])
        #expect(object["is_shared"] as? Bool == true && all.count == 2 && all[1]["state"] as? String == "unreachable" && all[1]["model"] == nil)
        #expect(all[0]["model"] as? String == "a/b" && all[0]["reads_tokens_per_second"] as? Int == 100 && all[0]["writes_tokens_per_second"] as? Int == 20)
        #expect(all[0]["memory_gb"] as? Double == 36 && all[0]["memory_free_gb"] as? Double == 10 && all[0]["processor_percent"] as? Int == 26 && all[0]["graphics_percent"] == nil)
        #expect((all[0]["other_models"] as? [[String: Any]])?.map { $0["model"] as? String } == ["c/d"])
    }
}
