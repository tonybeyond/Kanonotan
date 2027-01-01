import Foundation
import Synchronization
import Testing
@testable import KanonotanKit

/// Runs a program of macOS and gives what it says, with its status.
private func run(_ program: String, _ arguments: [String], input: String? = nil) throws -> (String, Int32) {
    let process = Process(), output = Pipe(), entry = Pipe()
    (process.executableURL, process.arguments) = (URL(filePath: program), arguments)
    (process.standardOutput, process.standardError, process.standardInput) = (output, output, entry)
    try process.run()
    if let input { try entry.fileHandleForWriting.write(contentsOf: Data(input.utf8)) }
    try entry.fileHandleForWriting.close()
    let data = try output.fileHandleForReading.readToEnd() ?? Data()
    process.waitUntilExit()
    return (String(decoding: data, as: UTF8.self), process.terminationStatus)
}

struct NetworkTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "kanonotan-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func writesACertificateOthersRead() throws {
        let authority = try PrivateAuthority(), folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "ca.pem")
        try Data(authority.pem.utf8).write(to: file)
        let (text, status) = try run("/usr/bin/openssl", ["x509", "-in", file.path, "-noout", "-text"])
        #expect(status == 0 && text.contains("CA:TRUE") && text.contains("Certificate Sign") && text.contains("DNS:local") && !text.contains("IP:"))
        #expect(try run("/usr/bin/openssl", ["verify", "-CAfile", file.path, file.path]).1 == 0)
    }

    /// Even with its secret key, nobody passes for a site with it.
    @Test func signsForNoSite() throws {
        let server = try FakeServer(from: 22_000, reply: ["HTTP/1.1 200 OK\r\n\r\nok"]), port = try #require(Relay.freePort(from: 22_050)), authority = try PrivateAuthority()
        let relay = try Relay(port: port, reach: .network(key: "k", identity: authority.identity(addresses: [], names: ["example.com"])), target: server.port)
        let folder = try folder(), file = folder.appending(path: "ca.pem")
        defer { relay.stop(); try? FileManager.default.removeItem(at: folder) }
        try Data(authority.pem.utf8).write(to: file)
        let (said, status) = try run("/usr/bin/curl", ["-sS", "-m", "10", "--cacert", file.path, "--resolve", "example.com:\(port):127.0.0.1", "-H", "x-api-key: k", "https://example.com:\(port)/v1/models"])
        #expect(status != 0 && server.requests.isEmpty, "\(said)")
    }

    @Test func keepsTheAuthorityAndRefusesAnotherKey() throws {
        let one = try PrivateAuthority(), two = try PrivateAuthority()
        #expect(PrivateAuthority(stored: one.stored)?.pem == one.pem)
        let mixed = one.stored.split(separator: " ")[0] + " " + two.stored.split(separator: " ")[1]
        #expect(PrivateAuthority(stored: String(mixed)) == nil && PrivateAuthority(stored: "") == nil && PrivateAuthority(stored: "a b") == nil)
    }

    /// With curl, as another computer would.
    @Test(.timeLimit(.minutes(1))) func encryptsWhatTheNetworkCarries() throws {
        let server = try FakeServer(from: 21_700, reply: ["HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n", #"{"usage":{"prompt_tokens":7},"#, #""choices":[{"message":{"content":"secret"}}]}"#])
        let port = try #require(Relay.freePort(from: 21_750)), authority = try PrivateAuthority(), recorder = TextRecorder(keepsText: false)
        let reach = Relay.Reach.network(key: "k", identity: try authority.identity(addresses: ["127.0.0.1"], names: ["test.local"]))
        let relay = try Relay(port: port, reach: reach, target: server.port, recorder: recorder)
        let folder = try folder(), file = folder.appending(path: "ca.pem")
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(authority.pem.utf8).write(to: file)
        func ask(_ more: [String], host: String = "127.0.0.1") throws -> (String, Int32) {
            try run("/usr/bin/curl", ["-sS", "-m", "10", "-w", " %{http_code}", "https://\(host):\(port)/v1/chat/completions"] + more)
        }
        let trust = ["--cacert", file.path], key = ["-H", "Authorization: Bearer k"]
        // A long request and its answer go through whole.
        let long = folder.appending(path: "body")
        try Data(#"{"messages":[{"role":"user","content":"\#(String(repeating: "x", count: 3_000_000))"}]}"#.utf8).write(to: long)
        let (reply, _) = try ask(trust + key + ["-A", "probe/1", "--data-binary", "@" + long.path])
        #expect(reply.contains("secret") && reply.hasSuffix(" 200"))
        #expect(server.requests.first?.count ?? 0 > 3_000_000 && server.requests.first?.contains("Bearer") == false)
        #expect(try ask(trust).0.hasSuffix(" 401"))
        #expect(try ask(trust + key + ["--resolve", "test.local:\(port):127.0.0.1", "-d", "{}"], host: "test.local").0.hasSuffix(" 200"))
        // Without the certificate, for a name it does not give, or in clear: nothing.
        #expect(try ask(key).1 != 0)
        #expect(try ask(trust + key + ["--resolve", "other.local:\(port):127.0.0.1"], host: "other.local").1 != 0)
        #expect(try run("/usr/bin/curl", ["-sS", "-m", "5", "http://127.0.0.1:\(port)/v1/models"] + key).1 != 0)
        #expect(server.requests.count == 2)
        // Who asked is known, what was said is not.
        let trace = try #require(recorder.texts.first)
        #expect(trace.origin == "127.0.0.1" && trace.sender == "probe" && trace.prompt == 7 && trace.messages.isEmpty && trace.answer.isEmpty)
        // One port, one listener; free again after.
        #expect(throws: Relay.Failure.self) { _ = try Relay(port: port, reach: reach, target: server.port) }
        relay.stop()
        try Relay(port: port, reach: reach, target: server.port).stop()
    }

    /// Encryption is turned on and off where others just asked, in clear or not.
    @Test(.timeLimit(.minutes(1))) func changesEncryptionOnTheSamePort() throws {
        let server = try FakeServer(from: 22_100, reply: ["HTTP/1.1 200 OK\r\n\r\nok"]), port = try #require(Relay.freePort(from: 22_150))
        let identity = try PrivateAuthority().identity(addresses: ["127.0.0.1"], names: [])
        for (scheme, own) in [("http", nil), ("https", identity), ("http", nil), ("https", identity)] {
            let relay = try Relay(port: port, reach: .network(key: "k", identity: own), target: server.port)
            defer { relay.stop() }
            #expect(try run("/usr/bin/curl", ["-sk", "-m", "10", "-H", "x-api-key: k", "\(scheme)://127.0.0.1:\(port)/v1/models"]).0 == "ok")
        }
    }

    /// An answer that gives no length ends with the connection: whole, and at once.
    @Test(.timeLimit(.minutes(1))) func endsAnEncryptedAnswer() throws {
        let server = try FakeServer(from: 21_900, reply: ["HTTP/1.1 200 OK\r\n\r\n"] + Array(repeating: String(repeating: "y", count: 100_000), count: 80))
        let port = try #require(Relay.freePort(from: 21_950)), authority = try PrivateAuthority()
        let relay = try Relay(port: port, reach: .network(key: "k", identity: authority.identity(addresses: ["127.0.0.1"], names: [])), target: server.port)
        defer { relay.stop() }
        for _ in 0..<5 {
            let (said, status) = try run("/usr/bin/curl", ["-sSk", "-m", "20", "-o", "/dev/null", "-w", "%{size_download} %{time_total}", "-H", "x-api-key: k", "https://127.0.0.1:\(port)/v1/models"])
            let parts = said.split(separator: " ").compactMap { Double($0) }
            #expect(status == 0 && parts.count == 2 && parts[0] == 8_000_000 && parts[1] < 2, "\(said)")
        }
    }

    @Test(.timeLimit(.minutes(1))) func tellsTheServerThatAnEncryptedClientLeft() async throws {
        let server = try FakeServer(from: 21_800, reply: ["HTTP/1.1 200 OK\r\n\r\n"] + Array(repeating: "word ", count: 200), isSlow: true)
        let port = try #require(Relay.freePort(from: 21_850)), authority = try PrivateAuthority()
        let relay = try Relay(port: port, reach: .network(key: "k", identity: authority.identity(addresses: ["127.0.0.1"], names: [])), target: server.port)
        defer { relay.stop() }
        #expect(try run("/usr/bin/curl", ["-sk", "-m", "1", "-H", "x-api-key: k", "https://127.0.0.1:\(port)/v1/models"]).1 == 28)
        for _ in 0..<100 where server.departures == 0 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(server.departures == 1)
    }

    /// The pieces of a call come one by one, each for a place the reader noted.
    @Test(arguments: [
        ("/v1/chat/completions", [#"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"read","arguments":"{"}}]}}]}"#, #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"}"}}]}}]}"#, #"{"choices":[{"delta":{"tool_calls":[{"index":1,"function":{"name":"secret"}}]}}]}"#, #"{"choices":[],"usage":{"prompt_tokens":9}}"#]),
        ("/v1/messages", [#"{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","name":"secret"}}"#, #"{"type":"content_block_delta","index":1,"delta":{"partial_json":"{"}}"#, #"{"type":"content_block_delta","index":1,"delta":{"partial_json":"}"}}"#, #"{"type":"message_delta","usage":{"input_tokens":9}}"#]),
        ("/v1/responses", [#"{"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","name":"secret"}}"#, #"{"type":"response.function_call_arguments.delta","output_index":0,"delta":"{"}"#, #"{"type":"response.function_call_arguments.delta","output_index":0,"delta":"}"}"#, #"{"type":"response.completed","response":{"usage":{"input_tokens":9}}}"#]),
    ]) func tracesCallsOfToolsWithoutKeepingThem(path: String, events: [String]) throws {
        let recorder = TextRecorder(keepsText: false)
        let head = try #require(HTTPHead(Data("POST \(path) HTTP/1.1\r\nContent-Length: 2".utf8)))
        let id = try #require(recorder.begin(head, from: "10.0.0.2"))
        recorder.sent(Data("{}".utf8), id)
        recorder.received(Data("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n".utf8), id)
        for event in events { recorder.received(Data("data: \(event)\n\n".utf8), id) }
        recorder.end(id)
        let trace = try #require(recorder.texts.first)
        #expect(trace.prompt == 9 && trace.isOver && !trace.contains("secret") && !trace.contains("{"))
    }

    @Test func writesCommandsAShellReads() throws {
        let authority = try PrivateAuthority()
        for certificate in [nil, authority.pem] {
            let remote = RemoteAgent(address: "https://192.168.1.2:8010", key: "kn-1", context: 65_536, certificate: certificate)
            for agent in RemoteAgent.agents {
                let command = try #require(remote.command(for: agent))
                // Stands for the agent, and tells what it got.
                let stand = "export HOME=$(mktemp -d); \(agent.rawValue)() { [ \"$1\" = --version ] && { echo 'opencode v2.5.1'; return; }; env; printf 'arg:%s\\n' \"$@\"; cat \"$HOME/.kanonotan/certificate.pem\" 2>/dev/null; rm -rf \"$HOME\"; }\n"
                for shell in ["/bin/zsh", "/bin/bash", "/bin/sh"] {
                    let (said, status) = try run(shell, [], input: stand + command + "\necho \"after:$ANTHROPIC_AUTH_TOKEN$KANONOTAN_KEY$OPENCODE_CONFIG_CONTENT.\"\n")
                    #expect(status == 0 && said.contains("192.168.1.2:8010") && said.contains("kn-1") && said.contains("65536") && said.hasSuffix("after:.\n"), "\(agent) \(shell): \(said.suffix(300))")
                    #expect(said.contains(authority.pem) == (certificate != nil))
                    if agent == .opencode { #expect(said.contains("arg:--standalone")) }
                }
            }
            #expect(remote.command(for: .hermes) == nil && remote.command(for: .pi) == nil)
        }
    }

    @Test func searchesAndWritesAConversation() {
        var text = RequestText(id: 1, date: .now, sender: "a", origin: nil)
        text.messages = [.init(role: "system", text: "Be brief."), .init(role: "user", text: String(repeating: "before ", count: 30) + "Où est l’Été ? " + String(repeating: "after ", count: 30)), .init(role: "tool", text: "a ```fence``` inside")]
        (text.answer, text.calls) = ("In July, été again", [.init(role: "read", text: #"{"path":"x"}"#)])
        #expect(text.contains("ete") && text.contains("\"path\"") && !text.contains("winter"))
        let found = text.excerpts(of: "été")
        #expect(found.map(\.role) == ["assistant", "user"] && found[1].text.hasPrefix("…") && found[1].text.hasSuffix("…") && found[1].text.count < 150)
        #expect(text.excerpts(of: "before", limit: 2).count == 2 && text.excerpts(of: "").isEmpty)
        let page = text.markdown(heading: "T") { $0.uppercased() }
        #expect(page.hasPrefix("# T\n\n## SYSTEM\n\nBe brief.") && page.contains("## TOOL\n\n````\na ```fence``` inside\n````") && page.hasSuffix("## CALL\n\n```\nread\n{\"path\":\"x\"}\n```\n"))
    }
}
