import Darwin
import Foundation
import Testing
@testable import KanonotanKit

@Suite struct LlamaFigures {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    /// As llama.cpp 1.2.0 wrote it on this Mac.
    private let log = """
    0.08.690.167 I slot       select: id  0 | task -1 | selected slot by LRU, n_tokens = 0, t_last = -1
    0.08.690.200 I slot launch_slot_: id  0 | task 1 | processing task, is_child = 0
    0.12.037.985 I slot print_timing: id  0 | task 1 | prompt processing, n_tokens =   2048, progress = 0.16, t =   3.35 s / 611.76 tokens per second
    1.55.553.094 I slot print_timing: id  0 | task 1 | prompt eval time =   43049.74 ms / 13146 tokens (    3.27 ms per token,   305.37 tokens per second)
    1.55.553.099 I slot print_timing: id  0 | task 1 |        eval time =    3813.13 ms /    80 tokens (   48.27 ms per token,    20.72 tokens per second)
    1.55.553.100 I slot print_timing: id  0 | task 1 |       total time =   46862.87 ms / 13226 tokens
    1.55.553.308 I slot      release: id  0 | task 1 | stop processing: n_tokens = 13225, truncated = 0
    1.56.282.499 I slot launch_slot_: id  0 | task 106 | processing task, is_child = 0
    1.57.683.415 I slot print_timing: id  0 | task 106 | prompt eval time =     498.09 ms /    12 tokens (   41.51 ms per token,    24.09 tokens per second)
    1.57.683.420 I slot print_timing: id  0 | task 106 |        eval time =     902.80 ms /    20 tokens (   47.52 ms per token,    21.05 tokens per second)
    1.57.683.623 I slot      release: id  0 | task 106 | stop processing: n_tokens = 13165, truncated = 0
    1.57.868.013 I slot launch_slot_: id  0 | task 128 | processing task, is_child = 0
    1.58.757.518 W srv          stop: cancel task, id_task = 128
    1.58.779.224 I slot      release: id  0 | task 128 | stop processing: n_tokens = 57, truncated = 0
    """

    @Test func followsRequestsInTheLog() throws {
        var journal = RequestJournal()
        for line in log.split(separator: "\n") { journal.take(llama: line, since: start) }
        #expect(journal.entries.map(\.step) == [.done, .done, .cancelled] && journal.count == 3)
        let first = journal.entries[0], second = journal.entries[1]
        #expect(abs(first.start.timeIntervalSince(start) - 8.69) < 0.01 && abs(second.start.timeIntervalSince(start) - 116.282) < 0.01)
        #expect(first.prompt == 13_146 && first.cached == 0 && first.written == 80)
        #expect(Int(first.readSpeed ?? 0) == 305 && Int(first.writingSpeed ?? 0) == 20 && first.wait == 43.04974)
        // Only twelve tokens were new: they tell nothing of the speed.
        #expect(second.prompt == 13_146 && second.cached == 13_134 && second.readSpeed == nil)
        // The cancelled one, which came last, does not count.
        #expect(CacheUse(from: RequestJournal()) == nil && CacheUse(from: journal)?.total == 13_146 && CacheUse(from: journal)?.cached == 13_134)
        #expect(journal.totals == .init(read: 26_292, cached: 13_134, written: 100))
    }

    @Test func showsARequestOnItsWay() throws {
        let metrics = Data("# HELP x\nllamacpp:prompt_tokens_total 13158\nllamacpp:prompt_tokens_cached_total 13134\nllamacpp:prompt_seconds_total 43.5453\nllamacpp:tokens_predicted_total 100\nllamacpp:tokens_predicted_seconds_total 4.71594\nllamacpp:prompt_tokens_seconds nan\n".utf8)
        func slots(_ prompt: Int, _ processed: Int, _ written: Int) -> Data {
            Data(#"[{"id":0,"n_ctx":32768,"is_processing":true,"id_task":1,"n_prompt_tokens":\#(prompt),"n_prompt_tokens_processed":\#(processed),"n_prompt_tokens_cache":0,"next_token":[{"n_decoded":\#(written)}]},{"id":1,"n_ctx":32768,"is_processing":false}]"#.utf8)
        }
        let status = try #require(ServerStatus(metrics: metrics, slots: slots(4096, 2048, 0), completed: 4, memory: 9))
        #expect(status.contextTokens == 32_768 && status.activeRequests == 1 && status.completedRequests == 4 && status.memoryBytes == 9)
        #expect(Int(status.readingTokensPerSecond ?? 0) == 302 && Int(status.tokensPerSecond ?? 0) == 21 && status.promptTokens == 26_292 && status.keptProposals == nil)
        #expect(status.requests == [LiveRequest(id: 1, phase: .reading, prompt: 4096, read: 2048, written: 0, age: 0)])
        var journal = RequestJournal()
        for line in log.split(separator: "\n").prefix(3) { journal.take(llama: line, since: start) }
        journal.take(status, at: start + 12)
        // The server knows only what it is about to read; its log knows the share.
        #expect(journal.entries[0].prompt == 12_800 && journal.entries[0].read == 2048 && journal.count == 1)
        let writing = try #require(ServerStatus(metrics: metrics, slots: slots(13_188, 13_146, 42), completed: 0, memory: nil))
        #expect(writing.requests == [LiveRequest(id: 1, phase: .writing, prompt: 13_146, read: 13_146, written: 42, age: 0)])
        #expect(status.resting(isAsleep: true, memory: 1).isReleased && status.resting(isAsleep: true, memory: 1).tokensRead == 13_158)
        #expect(ServerStatus(metrics: Data("{}".utf8), slots: nil, completed: 0, memory: nil) == nil)
        #expect(ServerStatus.memory(of: getpid()) ?? 0 > 1_000_000)
    }

    @Test func tellsWhyItDidNotStart() {
        #expect(LlamaRuntime.failure(in: "0.07 I srv x\n0.07.809.330 E llama_model_load: error loading model: unknown model architecture: 'dory2'\n0.07.809.499 E llama_model_load_from_file_impl: failed to load model") == "error: unknown model architecture: 'dory2'")
        #expect(LlamaRuntime.failure(in: "0.1.2.3 E srv start: couldn't bind\n0.1.2.4 I srv bye") == "error: srv start: couldn't bind")
        #expect(LlamaRuntime.failure(in: "sh: no such file") == "error: sh: no such file" && LlamaRuntime.failure(in: "") == "")
    }

    @Test func learnsWhatTheModelCan() {
        let one = LlamaProperties(Data(#"{"is_sleeping":true,"chat_template":"{% if enable_thinking %}","chat_template_caps":{"supports_reasoning_effort":true,"reasoning_effort_levels":["high","low","odd"]}}"#.utf8))
        #expect(one?.isAsleep == true && one?.reasoning == Reasoning(efforts: ["low", "high"], canTurnOff: true))
        #expect(LlamaProperties(Data(#"{"chat_template":"x"}"#.utf8))?.reasoning?.choices == [])
    }

    @Test func givesItsSettings() {
        var settings = ServeSettings()
        func arguments(_ maximum: Int? = nil) -> String { settings.llamaArguments(maximumContext: maximum, port: 8001).joined(separator: " ") }
        #expect(arguments() == "--alias kanonotan --host 127.0.0.1 --port 8001 --no-ui --offline --metrics --cors-origins localhost --ctx-size 65536 --cache-ram 2048 --sleep-idle-seconds 600")
        #expect(arguments(40_960).contains("--ctx-size 40960 "))
        (settings.context, settings.concurrentRequests, settings.cachePrecision, settings.idleReleaseMinutes, settings.reasoningEffort) = (16_384, 2, "int8", 5, "none")
        (settings.temperature, settings.topK, settings.minP, settings.thinkingBudget, settings.wholeInMemory, settings.neuralEngine) = (0.6, 20, 3, 500, true, false)
        #expect(arguments().hasSuffix("--ctx-size 16384 --cache-ram 2048 --parallel 2 --kv-unified --cache-type-k q8_0 --cache-type-v q8_0 --load-mode mmap+mlock --sleep-idle-seconds 300 --temp 0.6 --top-k 20 --reasoning off --reasoning-budget 500"))
        (settings.reasoningEffort, settings.idleReleaseMinutes) = ("high", 0)
        #expect(arguments().contains("--reasoning-effort high") && !arguments().contains("sleep"))
    }

    @Test func keepsTheChoiceOfTheEngine() throws {
        var settings = ServeSettings(); settings.engine = .llama
        let data = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(ServeSettings.self, from: data) == settings)
        #expect(try JSONDecoder().decode(ServeSettings.self, from: Data(#"{"engine":"later","topK":3}"#.utf8)).topK == 3)
    }

    @Test func looksAtWhoAsks() throws {
        func isOwn(_ lines: String...) -> Bool { HTTPHead(Data((["GET / HTTP/1.1"] + lines).joined(separator: "\r\n").utf8))?.isFromThisMac ?? false }
        #expect(isOwn("Host: 127.0.0.1:8000") && isOwn("Host: LOCALHOST") && isOwn("Host: host.lima.internal:8000", "Origin: http://localhost:3000"))
        #expect(!isOwn() && !isOwn("Host: evil.example:8000") && !isOwn("Host: localhost", "Host: evil.example"))
        for origin in ["https://evil.example", "null", "http://localhost.evil.example", "http://localhost@evil.example", "http://evil.example/localhost"] { #expect(!isOwn("Host: localhost", "Origin: " + origin)) }
        var head = try #require(HTTPHead(Data("GET / HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive".utf8)))
        head.closeAfter()
        #expect(head.lines == ["GET / HTTP/1.1", "Connection: close", "Host: localhost"])
    }

    @Test func opensAgentsWithoutSplash() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = try #require(try Agent.claude.writeDirectScript(in: folder, port: 8000, context: 40_960, folder: folder))
        let text = try String(contentsOf: script, encoding: .utf8)
        #expect(text.contains("http://127.0.0.1:8000") && text.contains("40960") && !text.contains("splash"))
        for agent in [Agent.claude, .opencode, .codex] {
            let command = try #require(agent.directCommand(port: 8000, context: 40_960)), check = Process()
            #expect(command.contains("AUTO_COMPACT") == false && command.contains("CLAUDE_CODE_MAX_OUTPUT_TOKENS=8192") == (agent == .claude))
            #expect(agent != .claude || agent.directCommand(port: 8000, context: 262_144)?.contains("AUTO_COMPACT_WINDOW=262144") == true)
            check.executableURL = URL(filePath: "/bin/zsh")
            check.arguments = ["-nc", command]
            try check.run()
            check.waitUntilExit()
            #expect(check.terminationStatus == 0)
        }
        #expect(try Agent.pi.writeDirectScript(in: folder, port: 8000, context: 1, folder: folder) == nil)
    }
}

@MainActor @Suite final class LlamaServer {
    private let folder = URL.temporaryDirectory.appending(path: "kanonotan-" + UUID().uuidString)

    isolated deinit { try? FileManager.default.removeItem(at: folder) }

    private func runtime(_ script: String) throws -> LlamaRuntime {
        let program = folder.appending(path: "bin/llama-server"), files = FileManager.default
        try files.createDirectory(at: program.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createDirectory(at: folder.appending(path: "Cellar/llama.cpp/1.2.0"), withIntermediateDirectories: true)
        try files.createDirectory(at: folder.appending(path: "opt"), withIntermediateDirectories: true)
        try files.createSymbolicLink(at: folder.appending(path: "opt/llama.cpp"), withDestinationURL: folder.appending(path: "Cellar/llama.cpp/1.2.0"))
        try Data(("#!/bin/sh\n" + script).utf8).write(to: program)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        return try #require(LlamaRuntime.find(in: ["/nowhere", folder.path]))
    }

    private var model: LocalModel {
        LocalModel(place: ModelPlace(kind: .folder, folder: folder), name: "m/a", files: [folder.appending(path: "a.gguf")], folder: nil, projector: folder.appending(path: "p.gguf"),
                   size: 1, architecture: "qwen3", shape: nil, isComplete: true)
    }

    private func wait(_ what: Comment, until done: () -> Bool) async throws {
        for _ in 0..<500 where !done() { try await Task.sleep(for: .milliseconds(20)) }
        #expect(done(), what)
    }

    @Test func servesBehindTheGuard() async throws {
        let runtime = try runtime(#"echo "$@" > "\#(folder.path)/args"; env > "\#(folder.path)/env"; trap 'exit 0' TERM; while :; do sleep 0.1; done"#)
        #expect(runtime.version == "1.2.0" && LlamaRuntime.find(in: ["/nowhere"]) == nil)
        let server = ServerController(log: folder.appending(path: "logs/server.log"), records: folder, links: folder.appending(path: "links"))
        let port = try #require(Relay.freePort(from: 19_100))
        server.start("m/a", local: model, files: model, port: port, settings: ServeSettings(), runtime: runtime)
        #expect(server.state == .starting(nil) && server.engine == .llama && server.enginePort != port)
        let engine = try FakeServer(from: server.enginePort, reply: ["HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nllamacpp:prompt_tokens_total 18\n"])
        #expect(engine.port == server.enginePort)
        try await wait("ready") { server.state == .ready && server.status?.tokensRead == 18 }
        // The fake engine answers from elsewhere, maybe before this one has written what it was given.
        try await wait("arguments") { (try? String(contentsOf: folder.appending(path: "args"), encoding: .utf8))?.hasSuffix("\n") == true }
        let arguments = try String(contentsOf: folder.appending(path: "args"), encoding: .utf8)
        #expect(arguments.contains("--model \(folder.path)/a.gguf") && arguments.contains("--mmproj \(folder.path)/p.gguf") && arguments.contains("--port \(server.enginePort)"))
        func status(_ origin: String) async throws -> Int? {
            var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/v1/models")), timeoutInterval: 10)
            request.setValue(origin, forHTTPHeaderField: "Origin")
            return (try await URLSession(configuration: .ephemeral).data(for: request).1 as? HTTPURLResponse)?.statusCode
        }
        #expect(try await status("https://evil.example") == 403)
        #expect(try await status("http://localhost:3000") == 200)
        await server.stop()
        try await wait("stopped") { server.state == .stopped && !server.isRunning }
    }

    @Test func tellsAFailure() async throws {
        let runtime = try runtime("echo \"0.07.1.2 E llama_model_load: error loading model: unknown model architecture: 'new'\"; exit 1")
        let server = ServerController(log: folder.appending(path: "logs/server.log"), records: folder, links: folder.appending(path: "links"))
        server.start("m/a", local: nil, files: model, port: try #require(Relay.freePort(from: 19_200)), settings: ServeSettings(), runtime: runtime)
        try await wait("the end") { server.state == .failed("error: unknown model architecture: 'new'") }
    }

    /// Kanonotan may end without a word to its server.
    @Test func endsWithItsOwner() async throws {
        let runtime = try runtime("trap 'exit 7' TERM; while :; do sleep 0.1; done")
        let owner = Process()
        owner.executableURL = URL(filePath: "/bin/sleep")
        owner.arguments = ["60"]
        try owner.run()
        let program = try Program(runtime.serve(files: (folder.appending(path: "a.gguf"), nil), maximumContext: nil, port: 9, settings: ServeSettings(), owner: owner.processIdentifier))
        try await Task.sleep(for: .milliseconds(500))
        owner.terminate()
        owner.waitUntilExit()
        #expect(await program.exit.value == 7)
    }

    @Test func givesEachArchitectureItsOwn() throws {
        let recipe = try #require(LlamaRecipe.of("dory2")), engines = folder.appending(path: "engines")
        #expect(LlamaRecipe.of("qwen3") == nil && LlamaRecipe.of(nil) == nil && recipe.runtime(in: engines) == nil)
        #expect(LlamaRecipe.all.allSatisfy { $0.revision.wholeMatch(of: /[0-9a-f]{40}/) != nil && $0.repository.scheme == "https" && $0.loops.contains($0.usualLoops) })

        let program = engines.appending(path: "dory2-c7a2009584/llama-server")
        try FileManager.default.createDirectory(at: program.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: program)
        #expect(recipe.runtime(in: engines) == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
        #expect(recipe.runtime(in: engines)?.version == "c7a2009584")
        try recipe.remove(from: engines)
        #expect(recipe.runtime(in: engines) == nil)
    }

    @Test func setsThePasses() throws {
        let recipe = try #require(LlamaRecipe.of("dory2"))
        func said(_ change: (inout ServeSettings) -> Void) -> String { var settings = ServeSettings(); change(&settings); return recipe.arguments(settings).joined(separator: " ") }
        #expect(said { _ in }.contains("dory2.num_loops=int:2,dory2.recurrent_kv_cache_mode=str:per_loop") && said { _ in }.contains("--reasoning-budget 2048") && said { _ in }.contains("--parallel 1"))
        #expect(said { $0.loops = 4 }.contains("num_loops=int:4") && said { $0.loops = 9 }.contains("num_loops=int:2"))
        let own = said { ($0.temperature, $0.topK, $0.thinkingBudget, $0.concurrentRequests) = (0.2, 5, 100, 3) }
        #expect(!own.contains("--temp ") && !own.contains("--top-k") && !own.contains("--reasoning-budget") && !own.contains("--parallel") && own.contains("--top-p 0.95"))
        #expect(!said { $0.reasoningEffort = "none" }.contains("--reasoning-budget"))
        var kept = ServeSettings()
        kept.loops = 3
        #expect(try JSONDecoder().decode(ServeSettings.self, from: JSONEncoder().encode(kept)) == kept)
    }

    /// The model is read, and nothing else of the user's folders.
    @Test func runsClosed() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Caches/kanonotan-test-\(UUID())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let model = home.appending(path: "it's a (model).gguf"), other = home.appending(path: "other"), link = home.appending(path: "link.gguf")
        for file in [model, other] { try Data("x".utf8).write(to: file) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: model)
        func run(_ program: String, _ arguments: String...) throws -> Int32 {
            let all = LlamaRuntime.closed(URL(filePath: program), [link]) + [program] + arguments, process = Process()
            (process.executableURL, process.arguments, process.currentDirectoryURL) = (URL(filePath: all[0]), Array(all.dropFirst()), URL(filePath: "/"))
            (process.standardOutput, process.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice)
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }
        #expect(try run("/bin/cat", link.path) == 0 && run("/bin/cat", model.path) == 0)
        #expect(try run("/bin/cat", other.path) != 0 && run("/usr/bin/touch", home.appending(path: "new").path) != 0)
        #expect(try run("/usr/bin/nc", "-z", "-w", "2", "127.0.0.1", "22") != 0)
    }
}
