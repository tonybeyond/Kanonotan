import Darwin
import Foundation
import Testing
@testable import KanonotanKit

/// A server that notes what it gets and answers with `reply`, then closes, as Splash does.
final class FakeServer: @unchecked Sendable {
    let port: Int
    private let listener: Int32
    private let lock = NSLock()
    private var got: [String] = []
    private var left = 0
    var requests: [String] { lock.withLock { got } }
    /// How many clients went before the end of their answer.
    var departures: Int { lock.withLock { left } }

    init(from start: Int, reply: [String], isSlow: Bool = false, respond: (@Sendable (String) -> [String])? = nil) throws {
        let free = try #require(Relay.freePort(from: start))
        port = free
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        self.listener = listener
        var yes: Int32 = 1
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &yes, 4)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(free).bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let isBound = Relay.soon { withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, 16) } } == 0 }
        try #require(isBound && listen(listener, 16) == 0)
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(listener, nil, nil)
                guard client >= 0 else { return }
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
                Thread.detachNewThread { [self] in answer(client, reply, isSlow, respond) }
            }
        }
    }

    private func answer(_ client: Int32, _ reply: [String], _ isSlow: Bool, _ respond: ((String) -> [String])?) {
        defer { close(client) }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65536)
        func isWhole() -> Bool {
            guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return false }
            let head = String(decoding: data[..<end.lowerBound], as: UTF8.self).lowercased()
            let length = head.firstMatch(of: /content-length: (\d+)/).flatMap { Int($0.1) } ?? 0
            return data.count - end.upperBound >= length
        }
        while !isWhole() {
            let count = recv(client, &buffer, buffer.count, 0)
            guard count > 0 else { return }
            data += buffer[..<count]
        }
        lock.withLock { got.append(String(decoding: data, as: UTF8.self)) }
        for part in respond?(String(decoding: data, as: UTF8.self)) ?? reply {
            let bytes = Array(part.utf8)
            send(client, bytes, bytes.count, 0)
            if isSlow {
                usleep(50_000)
                let count = recv(client, &buffer, 1, MSG_DONTWAIT)
                // Closed, or cut with part of the answer unread.
                if count == 0 || count < 0 && errno != EAGAIN { lock.withLock { left += 1 }; return }
            }
        }
    }
}

private func ask(_ port: Int, _ path: String = "/v1/chat/completions", _ body: String? = nil, headers: [String: String] = [:]) async throws -> (String, Int) {
    var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)\(path)")), timeoutInterval: 10)
    if let body { (request.httpMethod, request.httpBody) = ("POST", Data(body.utf8)) }
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    let session = URLSession(configuration: .ephemeral)
    let (data, response) = try await session.data(for: request)
    return (String(decoding: data, as: UTF8.self), (response as? HTTPURLResponse)?.statusCode ?? 0)
}

private let ok = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n"
private let stream = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"

@Suite struct RelayTests {
    @Test func passesRequestsUnchangedAndReadsThem() async throws {
        let server = try FakeServer(from: 18_100, reply: [stream,
            #"data: {"choices":[{"delta":{"reasoning_content":"Hm"}}]}"# + "\n\ndata: {\"choices\":[{\"delta\":{\"content\":\"Bon",
            "jour é\"}}]}\n\n", #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"read","arguments":"{\"a\""}}]}}]}"# + "\n\n",
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":":1}"}}]}}],"usage":{"prompt_tokens":12}}"# + "\n\ndata: [DONE]\n\n"])
        let port = try #require(Relay.freePort(from: 18_200)), recorder = TextRecorder()
        let relay = try Relay(port: port, reach: .thisMac, target: server.port, recorder: recorder)
        defer { relay.stop() }
        let body = #"{"messages":[{"role":"system","content":"Be brief"},{"role":"user","content":[{"type":"text","text":"Hi"},{"type":"image_url"}]}],"tools":[{},{}]}"#
        let (answer, status) = try await ask(port, "/v1/chat/completions", body, headers: ["User-Agent": "OpenCode/2.1 (x)"])
        #expect(status == 200 && answer.hasSuffix("[DONE]\n\n"))
        #expect(server.requests.first?.hasSuffix(body) == true)
        // The server checks the name it was asked by.
        #expect(server.requests.first?.contains("Host: 127.0.0.1:\(port)") == true)
        while recorder.texts.first?.isOver != true { try await Task.sleep(for: .milliseconds(10)) }
        let text = try #require(recorder.texts.first)
        #expect(text.sender == "OpenCode" && text.tools == 2 && text.prompt == 12)
        #expect(text.messages == [.init(role: "system", text: "Be brief"), .init(role: "user", text: "Hi\n\n[image_url]")])
        #expect(text.thinking == "Hm" && text.answer == "Bonjour é" && text.calls == [.init(role: "read", text: #"{"a":1}"#)])
    }

    @Test func opensOnlyTheAPIToTheNetworkAndOnlyWithTheKey() async throws {
        let server = try FakeServer(from: 18_300, reply: [ok, "{}"])
        let port = try #require(Relay.freePort(from: 18_400))
        let relay = try Relay(port: port, reach: .network(key: "secret"), target: server.port)
        defer { relay.stop() }
        #expect(try await ask(port, "/v1/models").1 == 401)
        #expect(try await ask(port, "/v1/models", headers: ["x-api-key": "secres"]).1 == 401)
        #expect(try await ask(port, "/v1/models", headers: ["x-api-key": "secret", "Authorization": "Bearer other"]).1 == 401)
        #expect(try await ask(port, "/status", headers: ["x-api-key": "secret"]).1 == 404)
        #expect(server.requests.isEmpty)
        #expect(try await ask(port, "/v1/models", headers: ["Authorization": "Bearer secret"]).1 == 200)
        #expect(try await ask(port, "/v1/messages", "{}", headers: ["x-api-key": "secret"]).1 == 200)
        #expect(server.requests.count == 2)
        #expect(server.requests.allSatisfy { !$0.contains("secret") && $0.contains("Host: 127.0.0.1\r\n") })
    }

    @Test func saysThatNoModelRuns() async throws {
        let port = try #require(Relay.freePort(from: 18_500)), nobody = try #require(Relay.freePort(from: port + 1))
        let relay = try Relay(port: port, reach: .thisMac, target: nobody)
        #expect(try await ask(port, "/v1/chat/completions", String(repeating: "x", count: 500_000)).1 == 503)
        #expect(throws: Relay.Failure.self) { try Relay(port: port, reach: .thisMac, target: nobody) }
        relay.stop()
        // At once, for the next model.
        try Relay(port: port, reach: .thisMac, target: nobody).stop()
    }

    @Test func tellsTheServerThatTheClientLeft() async throws {
        let server = try FakeServer(from: 18_600, reply: [stream] + Array(repeating: "data: {}\n\n", count: 100), isSlow: true)
        let port = try #require(Relay.freePort(from: 18_700))
        let relay = try Relay(port: port, reach: .thisMac, target: server.port, recorder: TextRecorder())
        defer { relay.stop() }
        let asking = Task { try await ask(port, "/v1/chat/completions", "{}") }
        while server.requests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        asking.cancel()
        let end = ContinuousClock.now + .seconds(3)
        while server.departures == 0, .now < end { try await Task.sleep(for: .milliseconds(20)) }
        #expect(server.departures == 1)
    }

    @Test func readsHeadsStrictly() throws {
        func head(_ text: String) -> HTTPHead? { HTTPHead(Data(text.utf8)) }
        #expect(head("GET /v1/models HTTP/1.1\r\nHost: a")?.isAPI == true)
        #expect(head("GET /v1/../status HTTP/1.1\r\nHost: a")?.isAPI == false)
        #expect(head("GET /v1/%2e%2e/status HTTP/1.1\r\nHost: a")?.isAPI == false)
        #expect(head("GET http://x/v1/models HTTP/1.1\r\nHost: a") == nil)
        #expect(head("GET /v1/models HTTP/1.1\r\nHost: a\nx-api-key: b") == nil)
        #expect(head("GET /v1/models HTTP/1.1\r\n x-api-key: b") == nil)
        #expect(head("GET /v1/models HTTP/1.1\r\nx-api-key : b") == nil)
        #expect(head("GET /v1/models HTTP/1.1\r\nHost: a")?.hasKey("") == false)
        #expect(Relay.isPrivate(192 << 24 | 168 << 16 | 1) && Relay.isPrivate(100 << 24 | 90 << 16) && !Relay.isPrivate(8 << 24 | 8) && !Relay.isPrivate(172 << 24 | 32 << 16))
    }

    private func read(_ path: String, _ body: String, _ parts: [String]) throws -> RequestText {
        let recorder = TextRecorder()
        let head = try #require(HTTPHead(Data("POST \(path) HTTP/1.1\r\nContent-Length: \(body.utf8.count)".utf8)))
        let id = try #require(recorder.begin(head))
        // Cut anywhere, even inside a letter.
        for byte in body.utf8 { recorder.sent(Data([byte]), id) }
        for byte in parts.joined().utf8 { recorder.received(Data([byte]), id) }
        recorder.end(id)
        return try #require(recorder.texts.first)
    }

    @Test func readsMessages() throws {
        let asked = #"{"system":[{"type":"text","text":"S"}],"messages":[{"role":"user","content":"Go"},{"role":"assistant","content":[{"type":"text","text":"I look"},{"type":"tool_use","name":"Read","input":{"f":"a/b"}}]},{"role":"user","content":[{"type":"tool_result","content":[{"type":"text","text":"file"}]}]}]}"#
        let text = try read("/v1/messages", asked, [stream,
            "event: message_start\n", #"data: {"type":"message_start","message":{"usage":{"input_tokens":5,"cache_read_input_tokens":20}}}"#, "\n\n",
            #"data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"mm"}}"#, "\n\n",
            #"data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"né"}}"#, "\n\n",
            #"data: {"type":"content_block_start","index":2,"content_block":{"type":"tool_use","name":"Edit"}}"#, "\n\n",
            #"data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{}"}}"#, "\n\n",
            #"data: {"type":"message_delta","usage":{"output_tokens":3}}"#, "\n\n"])
        #expect(text.messages.map(\.role) == ["system", "user", "assistant", "tool"])
        #expect(text.messages[2].text == "I look\n\n→ Read {\"f\":\"a/b\"}" && text.messages[3].text == "file")
        #expect(text.thinking == "mm" && text.answer == "né" && text.calls == [.init(role: "Edit", text: "{}")] && text.prompt == 25)
        let whole = try read("/v1/messages", asked, [ok, #"{"content":[{"type":"text","text":"A"},{"type":"tool_use","name":"Edit","input":{"x":1}}],"usage":{"input_tokens":7}}"#])
        #expect(whole.answer == "A" && whole.calls == [.init(role: "Edit", text: #"{"x":1}"#)] && whole.prompt == 7)
    }

    @Test func readsResponses() throws {
        let asked = #"{"instructions":"I","input":[{"type":"message","role":"user","content":[{"type":"input_text","text":"Go"}]},{"type":"function_call","name":"sh","arguments":"{}"},{"type":"function_call_output","output":"done"}]}"#
        let text = try read("/v1/responses", asked, [stream,
            #"data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","name":"sh"}}"#, "\n\n",
            #"data: {"type":"response.function_call_arguments.delta","output_index":0,"delta":"{\"c\":1}"}"#, "\n\n",
            #"data: {"type":"response.output_text.delta","output_index":1,"delta":"ok"}"#, "\n\n",
            #"data: {"type":"response.completed","response":{"usage":{"input_tokens":9}}}"#, "\n\n"])
        #expect(text.messages == [.init(role: "system", text: "I"), .init(role: "user", text: "Go"), .init(role: "assistant", text: "→ sh {}"), .init(role: "tool", text: "done")])
        #expect(text.answer == "ok" && text.calls == [.init(role: "sh", text: #"{"c":1}"#)] && text.prompt == 9)
    }

    @Test func keepsTheReasonOfARefusal() throws {
        let text = try read("/v1/messages", "{}", ["HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\n\r\n", #"{"error":{"message":"too long"}}"#])
        #expect(text.failure == "too long")
    }

    @Test func findsTheTextOfEachRequest() throws {
        var journal = RequestJournal()
        journal.take(line: "2026-12-30 10:00:05 Started · request 1 · input 100 · cached 0")
        journal.take(line: "2026-12-30 10:00:05 Started · request 2 · input 200 · cached 0")
        journal.take(line: "2026-12-30 10:05:00 Started · request 3 · input 300 · cached 0")
        let start = journal.entries[0].start
        func text(_ id: Int, _ delay: Double, _ prompt: Int64?) -> RequestText {
            var text = RequestText(id: id, date: start + delay, sender: nil, origin: nil)
            text.prompt = prompt
            return text
        }
        let found = journal.texts(among: [text(1, 0.2, nil), text(2, 0.3, 100)])
        #expect(found.mapValues(\.id) == [0: 2, 1: 1])
    }

    @Test func forgetsTheOldest() throws {
        let recorder = TextRecorder(), head = try #require(HTTPHead(Data("POST /v1/messages HTTP/1.1\r\nContent-Length: 2".utf8)))
        for _ in 0..<60 { recorder.end(try #require(recorder.begin(head))) }
        #expect(recorder.texts.count == TextRecorder.limit && recorder.texts.last?.id == 60)
        #expect(recorder.begin(try #require(HTTPHead(Data("POST /v1/messages/count_tokens HTTP/1.1\r\nContent-Length: 2".utf8)))) == nil)
        recorder.clear()
        #expect(recorder.texts.isEmpty)
    }

    @Test func keepsTheCacheWhenAsked() throws {
        var settings = ServeSettings()
        settings.keepsCache = true
        #expect(settings.arguments(model: "a/b", port: 1).contains("--persistent-cache"))
        #expect(try JSONDecoder().decode(ServeSettings.self, from: JSONEncoder().encode(settings)).keepsCache)
        settings.diskCacheGB = 0
        #expect(!settings.arguments(model: "a/b", port: 1).contains("--persistent-cache"))
    }
}
