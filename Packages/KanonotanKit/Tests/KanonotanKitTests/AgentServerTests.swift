import Foundation
import Synchronization
import Testing
@testable import KanonotanKit

@Suite struct AgentServerTests {
    /// The server with what it wrote and what it sent.
    private final class Bench: Sendable {
        let lines = Mutex<[Data]>([]), sent = Mutex<[URLRequest]>([])

        func server(app: @escaping @Sendable (ControlRequest) async throws -> ControlReply = { _ in .port(8020, isShared: true) },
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

    /// Each answer finds its question, and what is no question gets an error.
    @Test func keepsToTheProtocol() async throws {
        let bench = Bench(), server = bench.server()
        func answers(_ line: String) throws -> [(id: Any?, code: Int?)] {
            let before = bench.lines.withLock { $0.count }
            server.take(Data(line.utf8))
            return try bench.lines.withLock { Array($0.dropFirst(before)) }.map { line in
                let one = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
                return (one["id"], (one["error"] as? [String: Any])?["code"] as? Int)
            }
        }
        for (line, code) in [("nonsense", -32700), ("{", -32700), ("[]", -32600), ("42", -32600), (#"{"method":"ping","id":null}"#, -32600), (#"{"method":"ping","id":{}}"#, -32600), (#"{"method":"ping","id":1.5}"#, -32600), ("{}", -32600)] {
            let all = try answers(line)
            #expect(all.count == 1 && all.first?.code == code && all.first?.id is NSNull, "\(line)")
        }
        for (line, code) in [(#"{"id":7}"#, -32600), (#"{"id":7,"method":"ping","params":[]}"#, -32602), (#"{"id":7,"method":"tools/call","params":{"name":"ask","arguments":"x"}}"#, -32602), (#"{"id":7,"method":"tools/call"}"#, -32602)] {
            let all = try answers(line)
            #expect(all.count == 1 && all.first?.code == code && all.first?.id as? Int == 7, "\(line)")
        }
        // Notifications, blank lines and answers to nobody get none.
        for line in ["", " \t\r\n", #"{"method":"notifications/initialized"}"#, #"{"method":"unknown"}"#, #"{"method":"notifications/cancelled","params":{"requestId":99}}"#, #"{"id":1,"result":{}}"#] { #expect(try answers(line).isEmpty, "\(line)") }
        let text = try answers(#"{"id":"a","method":"ping"}"#)
        #expect(text.count == 1 && text.first?.id as? String == "a" && text.first?.code == nil)
    }

    @Test func refusesWhatItCannotRead() async throws {
        let bench = Bench(), server = bench.server()
        let wrong = [#"{"prompt":5}"#, #"{"prompt":"Hi","computer":5}"#, #"{"prompt":"Hi","system":[]}"#, #"{"prompt":"Hi","max_tokens":"9"}"#, #"{"prompt":"Hi","max_tokens":1.5}"#, #"{"prompt":"Hi","max_tokens":-1}"#]
        for (id, arguments) in wrong.enumerated() {
            server.take(call(id, "ask", arguments))
            #expect(try await bench.told(id).isError, "\(arguments)")
        }
        #expect(bench.sent.withLock { $0.isEmpty })
        server.take(call(20, "ask", #"{"prompt":"Hi","computer":" Kanonotan/PC\n","system":null,"max_tokens":null}"#))
        #expect(try await bench.told(20).isError == false)
        let body = try bench.body()
        #expect(body["model"] as? String == "kanonotan/pc" && body["max_tokens"] == nil)
    }

    /// Without the shared address one model answers to every name: the wrong one would.
    @Test func asksNoOtherComputerWhenNoneIsShared() async throws {
        let bench = Bench(), server = bench.server(app: { _ in .port(8000, isShared: false) })
        server.take(call(1, "ask", #"{"prompt":"Hi","computer":"pc"}"#))
        #expect(try await bench.told(1).isError && bench.sent.withLock { $0.isEmpty })
        server.take(call(2, "ask", #"{"prompt":"Hi","computer":"kanonotan"}"#))
        #expect(try await bench.told(2) == ("391", false))
    }

    @Test func tellsWhyAnAnswerCannotBeRead() async throws {
        for (body, status, words) in [("<html>", 200, "could not be read"), ("<html>", 502, "error 502"), (#"{"error":"busy"}"#, 503, "busy"), (#"{"error":{"code":1},"message":"why"}"#, 500, "why"), (#"{"error":""}"#, 500, "error 500"), (#"{"choices":[{"message":{"content":""}}]}"#, 200, "empty")] {
            let bench = Bench()
            bench.server(post: { _ in (Data(body.utf8), status) }).take(call(1, "ask", #"{"prompt":"Hi"}"#))
            let told = try await bench.told(1)
            #expect(told.isError && told.text.contains(words), "\(body): \(told.text)")
        }
        let bench = Bench()
        bench.server(post: { _ in throw URLError(.cannotConnectToHost) }).take(call(1, "ask", #"{"prompt":"Hi"}"#))
        #expect(try await bench.told(1) == ("no model runs in Kanonotan now", true))
    }

    /// A second request with the id of one under way would take its place, and its cancellation.
    @Test(.timeLimit(.minutes(1))) func keepsOneRequestForEachID() async throws {
        let bench = Bench(), dropped = Mutex(0)
        let server = bench.server(post: { _ in
            do { try await Task.sleep(for: .seconds(50)) } catch { dropped.withLock { $0 += 1 }; throw error }
            return (Data(), 200)
        })
        server.take(call(1, "ask", #"{"prompt":"Hi"}"#))
        while bench.sent.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(10)) }
        server.take(call(1, "ask", #"{"prompt":"again"}"#))
        let line = try #require(bench.lines.withLock { $0.first }), refused = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
        #expect(refused["id"] is NSNull && (refused["error"] as? [String: Any])?["code"] as? Int == -32600)
        server.take(call(2, "ask", #"{"prompt":"Hi"}"#))
        while bench.sent.withLock({ $0.count }) < 2 { try await Task.sleep(for: .milliseconds(10)) }
        // The agent closes the input: all is dropped.
        server.stop()
        while dropped.withLock({ $0 }) < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(bench.sent.withLock { $0.count } == 2 && bench.lines.withLock { $0.count } == 1)
    }

    @Test(.timeLimit(.minutes(1))) func sendsNothingOnceCancelled() async throws {
        let bench = Bench(), isAsked = Mutex(false), mayGo = Mutex(false)
        let server = bench.server(app: { _ in
            isAsked.withLock { $0 = true }
            // As the socket of the app: it does not hear of the cancellation.
            while !mayGo.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(5)) }
            return .port(8020, isShared: true)
        })
        server.take(call(1, "ask", #"{"prompt":"Hi"}"#))
        while !isAsked.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
        server.take(Data(#"{"method":"notifications/cancelled","params":{"requestId":1}}"#.utf8))
        mayGo.withLock { $0 = true }
        try await Task.sleep(for: .milliseconds(200))
        #expect(bench.sent.withLock { $0.isEmpty } && bench.lines.withLock { $0.isEmpty })
    }

    /// Progress while it waits, none after the answer.
    @Test(.timeLimit(.minutes(1))) func tellsThatItWaits() async throws {
        let bench = Bench()
        let server = AgentServer(version: "1", beat: 1, app: { _ in .port(1, isShared: true) }, post: { _ in
            try await Task.sleep(for: .milliseconds(1_500))
            return (Data(#"{"choices":[{"message":{"content":"ok"}}]}"#.utf8), 200)
        }, write: { line in bench.lines.withLock { $0.append(line) } })
        server.take(Data(#"{"id":1,"method":"tools/call","params":{"name":"ask","arguments":{"prompt":"Hi"},"_meta":{"progressToken":"t"}}}"#.utf8))
        #expect(try await bench.told(1).text == "ok")
        try await Task.sleep(for: .milliseconds(1_200))
        let all = try bench.lines.withLock { $0 }.map { try #require(try JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
        #expect(all.count == 2 && all[0]["method"] as? String == "notifications/progress" && (all[0]["params"] as? [String: Any])?["progressToken"] as? String == "t" && all[1]["id"] as? Int == 1)
    }

    @Test func tellsNoFigureThatIsNone() {
        func computer(_ read: Double, _ share: Double) -> SwarmStatus.Computer {
            .init(name: "x", isThisMac: false, state: .ready, health: nil, pace: Pace(read: read, write: 0.05), load: MacLoad(memory: 1, used: 0, processor: share, graphics: 2))
        }
        #expect(computer(.leastNonzeroMagnitude, .nan).readsTokensPerSecond == nil && computer(0, 0).readsTokensPerSecond == nil && computer(.nan, 0).readsTokensPerSecond == nil)
        #expect(computer(1, .nan).processorPercent == nil && computer(1, -3).processorPercent == 0 && computer(1, 0).graphicsPercent == 100)
    }

    /// All but the window: the agent, the socket of the app, the shared address and two computers.
    @Test(.timeLimit(.minutes(1))) func goesFromTheAgentToTheComputers() async throws {
        func server(_ word: String, from port: Int) throws -> FakeServer {
            let body = #"{"choices":[{"message":{"content":"\#(word)"},"finish_reason":"stop"}],"usage":{"prompt_tokens":9,"completion_tokens":1}}"#
            return try FakeServer(from: port, reply: ["HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"])
        }
        let (first, second) = (try server("first", from: 27_100), try server("second", from: 27_150)), fleet = Fleet()
        let members = [first, second].enumerated().map { Fleet.Member(Node(name: $0.offset == 0 ? "First" : "Second PC", host: "127.0.0.1", port: $0.element.port), key: nil) }
        fleet.set(members)
        fleet.name([(members[0].id, "First"), (members[1].id, "Second PC")])
        for member in members { fleet.learn(member.id, NodeHealth(model: "m", context: 65_536), nil) }
        let port = try #require(Relay.freePort(from: 27_200)), relay = try Relay(port: port, reach: .fleet(fleet), target: 0)
        defer { relay.stop() }
        // Short: the path of a socket holds 103 bytes.
        let socket = URL(filePath: "/tmp/kn-\(UUID().uuidString.prefix(8))/s")
        defer { try? FileManager.default.removeItem(at: socket.deletingLastPathComponent()) }
        let status = SwarmStatus(isShared: true, computers: [.init(name: "kanonotan/first", isThisMac: false, state: .ready, health: nil)])
        try ControlSocket.listen(at: socket) { request in
            AsyncStream { $0.yield(request.command == .status ? .status(status) : .port(port, isShared: true)); $0.finish() }
        }
        let bench = Bench(), agent = AgentServer(version: "1", socket: socket) { line in bench.lines.withLock { $0.append(line) } }
        agent.take(call(1, "swarm_status"))
        #expect(try await bench.told(1).text.contains("kanonotan/first"))
        agent.take(call(2, "ask", #"{"prompt":"Hi","computer":"kanonotan/second-pc"}"#))
        #expect(try await bench.told(2) == ("second", false))
        #expect(first.requests.isEmpty && second.requests.count == 1 && second.requests.first?.contains(#""model":"m""#) == true)
        // Another conversation: the first of the list.
        agent.take(call(3, "ask", #"{"prompt":"Hello"}"#))
        #expect(try await bench.told(3) == ("first", false))
        agent.take(call(4, "ask", #"{"prompt":"Hi","computer":"nobody"}"#))
        let unknown = try await bench.told(4)
        #expect(unknown.isError && unknown.text.contains("no computer has the name"))
        // The figures of each, for the window of the requests.
        for _ in 0..<100 where fleet.log.totals(of: members[1].id).read == 0 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(fleet.log.totals(of: members[1].id) == .init(read: 9, cached: 0, written: 1))
        let closed = Bench()
        AgentServer(version: "1", socket: socket.appendingPathExtension("none")) { line in closed.lines.withLock { $0.append(line) } }.take(call(5, "ask", #"{"prompt":"Hi"}"#))
        #expect(try await closed.told(5).text.contains("not open"))
    }
}
