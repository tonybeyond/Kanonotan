import Foundation
import Testing
@testable import KanonotanKit

@Suite struct Output {
    @Test func readsEvents() {
        #expect(SplashEvent(line: #" {"event": "download", "repo": "a/b", "done": 12, "total": 9} "#) == .download(repository: "a/b", done: 9, total: 9))
        #expect(SplashEvent(line: #"{"event":"download","repo":"a/b","done":true,"total":9}"#) == nil)
        #expect(SplashEvent(line: #"{"event":"download","repo":"a/b","done":0,"total":0}"#) == nil)
        #expect(SplashEvent(line: #"{"event":"prepared","outcome":"new"}"#) == .prepared)
        #expect(SplashEvent(line: #"{"event":"removed","bytes":23200000000}"#) == .removed(bytes: 23_200_000_000))
        #expect(SplashEvent(line: #"{"event":"error","kind":null,"message":"m","needed":1}"#) == .failure(kind: nil, message: "m"))
        #expect(SplashEvent(line: #"{"event":"error","kind":"auth","message":"m"}"#) == .failure(kind: "auth", message: "m"))
        #expect(SplashEvent(line: "error: no") == nil && SplashEvent(line: "") == nil && SplashEvent(line: "[1]") == nil)
    }

    @Test func readsTheList() {
        let models = InstalledModel.list("""
        mlx-community/Qwen3.6-35B-A3B-4bit      21.48 GB  38740b847e4c
        unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M  23.20 GB  a483e9e6cbd5, 0123456789ab  files missing
        No installed models.
        """)
        #expect(models == [
            InstalledModel(id: "mlx-community/Qwen3.6-35B-A3B-4bit", size: 21_480_000_000, isComplete: true),
            InstalledModel(id: "unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M", size: 23_200_000_000, isComplete: false),
        ])
        #expect(models[0].variant == nil && models[1].variant == "UD-Q4_K_M" && models[1].repository == "unsloth/Qwen3.6-35B-A3B-GGUF")
    }

    @Test func readsTheServeRecord() {
        let warming = ServeRecord(Data(#"{"pid":17,"phase":"warming","warmup":{"steps_done":3,"steps":12}}"#.utf8))
        #expect(warming?.phase == .warming && warming?.progress == 0.25 && warming?.failure == nil)
        let failed = ServeRecord(Data(#"{"pid":17,"phase":"failed","failure":{"kind":"model","message":"no"}}"#.utf8))
        #expect(failed?.failure == "no" && failed?.pid == 17)
        let new = ServeRecord(Data(#"{"pid":17,"phase":"dreaming"}"#.utf8))
        #expect(new != nil && new?.phase == nil)
        #expect(ServeRecord(Data(#"{"pid":0,"phase":"ready"}"#.utf8)) == nil && ServeRecord(Data("x".utf8)) == nil)
    }

    @Test func readsTheStatus() {
        let status = ServerStatus(Data(#"{"maximum_context_tokens":102400,"capabilities":{"max_context_tokens":65536},"memory_actual":{"current_bytes":4294967296},"metrics":{"decode_tokens_per_second":91.5},"active_requests":[{"id":7}],"requests":{"completed":2},"weights":{"released":true}}"#.utf8))
        #expect(status?.contextTokens == 65_536 && status?.memoryBytes == 4_294_967_296 && status?.tokensPerSecond == 91.5)
        #expect(status?.activeRequests == 1 && status?.completedRequests == 2 && status?.isReleased == true)
        let empty = ServerStatus(Data(#"{"maximum_context_tokens":9,"metrics":{"decode_tokens_per_second":0}}"#.utf8))
        #expect(empty?.contextTokens == 9 && empty?.tokensPerSecond == nil && empty?.isReleased == false)
        #expect(ServerStatus(Data("[]".utf8)) == nil)
    }
}

@Suite struct Command {
    @Test func readsItsArguments() throws {
        #expect(try ControlCommand.request(["models"]) == ControlRequest(.models))
        #expect(try ControlCommand.request(["status"]) == ControlRequest(.status) && ControlCommand.isMeant(by: ["/A/MacOS/Kanonotan", "mcp"]))
        #expect(try ControlCommand.request(["compare", "a/b", "c/d", "--no-tools?"]) == ControlRequest(.compare, models: ["a/b", "c/d"], question: "--no-tools?"))
        #expect(try ControlCommand.request(["compare", "--no-tools", "a/b", "c/d", "Why?"])?.testsTools == false)
        #expect(try ControlCommand.request([]) == nil && ControlCommand.request(["compare", "--help"]) == nil)
        for wrong in [["compare"], ["compare", "a", "b"], ["compare", "a", "b", "c", "d"], ["compare", "--fast", "a", "b", "c"], ["models", "x"], ["serve"]] {
            #expect(throws: ControlCommand.Misuse.self) { try ControlCommand.request(wrong) }
        }
        #expect(ControlCommand.isMeant(by: ["/opt/homebrew/bin/kanonotan"]) && ControlCommand.isMeant(by: ["/A/MacOS/Kanonotan", "models"]))
        #expect(!ControlCommand.isMeant(by: ["/A/MacOS/Kanonotan"]) && !ControlCommand.isMeant(by: ["/A/MacOS/Kanonotan", "-HomebrewPrefix", "/x"]))
    }

    @Test func findsTheModel() {
        let known = [("a/b", "a/b"), ("c", "c (Ollama)"), ("c", "c (LM Studio)"), ("d", "d (Ollama)")]
        #expect(ControlCommand.place(of: "A/B", in: known) == 0 && ControlCommand.place(of: "c (LM Studio)", in: known) == 2)
        #expect(ControlCommand.place(of: "d", in: known) == 3 && ControlCommand.place(of: "c", in: known) == nil && ControlCommand.place(of: "", in: known) == nil)
    }

    @Test func saysThatTheAppIsClosed() {
        let nowhere = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        #expect(ControlCommand.run(["kanonotan", "models"], socket: nowhere) == 1 && ControlCommand.run(["kanonotan", "serve"], socket: nowhere) == 2)
    }
}

@Suite struct Answers {
    private func status(_ prompt: Int, _ reused: Int) throws -> ServerStatus {
        try #require(ServerStatus(Data(#"{"cache":{"prompt_tokens":\#(prompt),"reused_tokens":\#(reused)}}"#.utf8)))
    }

    @Test func tellsTheCacheOfTheLastPrompts() throws {
        #expect(CacheUse(from: nil, to: try status(0, 0)) == nil)
        #expect(CacheUse(from: nil, to: try status(1000, 0))?.share == 0)
        let second = try #require(CacheUse(from: try status(1000, 0), to: try status(3000, 1500)))
        #expect(second.cached == 1500 && second.total == 2000 && second.share == 0.75)
        #expect(CacheUse(from: try status(3000, 1500), to: try status(3000, 1500)) == nil)
        // After a restart of the engine.
        #expect(CacheUse(from: try status(3000, 1500), to: try status(400, 100))?.total == 400)
    }

    @Test func readsAnAnswer() throws {
        let answer = try #require(ModelAnswer(Data(#"{"choices":[{"message":{"content":"\n Hi "},"finish_reason":"length"}],"timings":{"prompt_ms":1500,"predicted_n":40,"predicted_per_second":20.5}}"#.utf8)))
        #expect(answer.text == "Hi" && answer.isCut && answer.tokensWritten == 40 && answer.writingSpeed == 20.5 && answer.wait == 1.5)
        let bare = try #require(ModelAnswer(Data(#"{"choices":[{"message":{"content":null},"finish_reason":"stop"}]}"#.utf8)))
        #expect(bare.text.isEmpty && !bare.isCut && bare.writingSpeed == nil && bare.wait == nil)
        #expect(ModelAnswer(Data(#"{"error":{"message":"no"}}"#.utf8)) == nil)
    }
}

@Suite struct Agents {
    @Test func quotesForBothShells() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "kanonotan \(UUID()) l'été $HOME")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // A program that tells where it runs and what it got.
        let program = folder.appending(path: "it's splash")
        try Data("#!/bin/sh\npwd -P\necho \"$@\"\n".utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        let script = try Agent.opencode.writeScript(in: folder.appending(path: "scripts"), program: program, port: 8123, folder: folder)
        #expect(try FileManager.default.attributesOfItem(atPath: script.path)[.posixPermissions] as? Int == 0o700)
        let run = Process(), pipe = Pipe()
        (run.executableURL, run.standardOutput, run.environment) = (script, pipe, ["SHELL": "/bin/sh", "HOME": folder.path])
        try run.run()
        let said = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n")
        #expect(said.last == "opencode --port 8123")
        #expect(said.dropLast().last?.hasSuffix(folder.lastPathComponent) == true)
    }

    @Test func givesACommandToCopy() {
        #expect(Agent.claude.command(port: 8000) == "splash claude --port 8000")
        #expect(Agent.allCases.map { $0.toolsCommand(program: "/My Apps/K") } == [
            "claude mcp add --scope user kanonotan -- '/My Apps/K' mcp", "opencode mcp add --global kanonotan -- '/My Apps/K' mcp",
            "codex mcp add kanonotan -- '/My Apps/K' mcp", "hermes mcp add kanonotan -- '/My Apps/K' mcp", "pi mcp add kanonotan -- '/My Apps/K' mcp",
        ])
        #expect(Shell.quoted("a/b:Q4_K") == "a/b:Q4_K" && Shell.quoted("it's") == #"'it'\''s'"# && Shell.quoted("") == "''")
    }
}

/// Shell scripts in the place of Splash's programs.
@MainActor @Suite(.timeLimit(.minutes(1))) final class Running {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "kanonotan-\(UUID())")

    deinit { try? FileManager.default.removeItem(at: folder) }

    private func runtime(python: String = "exit 0", splash: String = "exit 0") throws -> SplashRuntime {
        let files = FileManager.default
        for (path, text) in [("opt/splash/libexec/python/bin/python3", python), ("bin/splash", splash), ("opt/splash/libexec/install/models.py", "")] {
            let file = folder.appending(path: path)
            try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\n\(text)\n".utf8).write(to: file)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        return try #require(SplashRuntime(prefix: folder))
    }

    private func wait(_ what: Comment, until done: () -> Bool) async throws {
        for _ in 0..<500 where !done() { try await Task.sleep(for: .milliseconds(20)) }
        #expect(done(), what)
    }

    @Test func findsNothingWhereSplashIsMissing() {
        #expect(SplashRuntime.find(in: [folder.path]) == nil)
    }

    @Test func keepsTheTokenOutOfTheArgumentsAndTheServer() throws {
        let runtime = try runtime()
        let download = runtime.download("a/b:Q4", textOnly: true, token: "hf_x")
        #expect(download.environment["HF_TOKEN"] == "hf_x" && !download.arguments.joined().contains("hf_x"))
        #expect(download.arguments.suffix(5) == ["--model", "a/b:Q4", "--language-only", "prepare", "--json-progress"])
        let serve = runtime.serve("a/b", port: 8001, settings: ServeSettings(), owner: 42)
        #expect(serve.environment["HF_TOKEN"] == nil && serve.environment["SPLASH_APP_PID"] == "42")
        #expect(serve.arguments == ["serve", "--model", "a/b", "--port", "8001", "--no-webui", "--allowed-host", "host.lima.internal", "--served-model-name", "kanonotan", "--announce-served-name", "--offline"])
    }

    @Test func downloadsOneAfterTheOther() async throws {
        let library = ModelLibrary(runtime: try runtime(
            python: #"echo '{"event":"download","repo":"a/b","done":5,"total":10}'; sleep 0.2; echo "$5" >> done; echo '{"event":"prepared","outcome":"x"}'"#,
            splash: "echo 'a/b  1.00 GB  0123'"))
        library.download("a/b", textOnly: false, token: nil)
        library.download("c/d", textOnly: false, token: nil)
        library.download("c/d", textOnly: false, token: nil)
        try await wait("progress") { library.current?.fraction == 0.5 }
        #expect(library.waiting.contains("c/d"))
        try await wait("the end") { library.current == nil && library.waiting.isEmpty }
        #expect(library.installed.map(\.id) == ["a/b"] && library.failures.isEmpty)
        let done = try String(contentsOf: folder.appending(path: "opt/splash/libexec/done"), encoding: .utf8)
        #expect(done == "a/b\nc/d\n")
    }

    @Test func fetchesTheDraftALocalModelNeeds() async throws {
        let refusal = "error: cannot prepare /m/a.gguf: cannot resolve o/d-DFlash2: offline; run 'hf download o/d-DFlash2' (hf comes with pip)"
        let runtime = try runtime(python: #"echo "$@" >> args"#, splash: "echo \"\(refusal)\" >&2; exit 1")
        let server = ServerController(log: folder.appending(path: "server.log"), records: folder, links: folder.appending(path: "links"))
        let model = LocalModel(place: ModelPlace(kind: .folder, folder: folder), name: "m/a", files: [folder.appending(path: "a.gguf")], folder: nil, projector: nil,
                               size: 1, architecture: "qwen35", shape: nil, isComplete: true)
        server.start(model, port: 8000, settings: ServeSettings(), runtime: runtime)
        try await wait("the refusal") { server.missingDraft != nil }
        #expect(server.missingDraft == "o/d-DFlash2" && server.local == model)
        let library = ModelLibrary(runtime: runtime)
        var isThere = false
        library.downloadDraft("o/d-DFlash2", token: nil) { isThere = true }
        try await wait("the end") { isThere }
        #expect(try String(contentsOf: folder.appending(path: "opt/splash/libexec/args"), encoding: .utf8).contains("component --kind draft --repo o/d-DFlash2"))
        // The same words for a model of the cache are no such offer.
        server.start("m/a", port: 8000, settings: ServeSettings(), runtime: runtime)
        try await wait("the failure") { if case .failed = server.state { true } else { false } }
        #expect(server.missingDraft == nil)
    }

    @Test func tellsWhyADownloadFailed() async throws {
        let library = ModelLibrary(runtime: try runtime(python: #"echo '{"event":"error","kind":"disk","message":"full"}'; echo 'error: full' >&2; exit 1"#))
        library.download("a/b", textOnly: false, token: nil)
        try await wait("the failure") { library.failures["a/b"] != nil && library.current == nil }
        #expect(library.failures["a/b"] == .init(kind: "disk", message: "full"))
    }

    @Test func cancelsWithoutAFailure() async throws {
        let library = ModelLibrary(runtime: try runtime(python: #"echo '{"event":"download","repo":"a/b","done":1,"total":10}'; exec sleep 30"#))
        library.download("a/b", textOnly: false, token: nil)
        try await wait("progress") { library.current?.fraction != nil }
        library.cancel("a/b")
        try await wait("the end") { library.current == nil }
        #expect(library.failures.isEmpty)
    }

    /// The variants of a repository share files, which a removal would take from under a download.
    @Test func neverRemovesDuringADownloadOfTheSameRepository() async throws {
        let library = ModelLibrary(runtime: try runtime(python: #"for last; do :; done; echo "start $last" >> done; sleep 0.4; echo "end $last" >> done"#))
        library.download("a/b:Q4", textOnly: false, token: nil)
        try await wait("the download") { library.current != nil }
        async let removal: Void = library.remove("a/b:Q8")
        try await wait("the removal") { library.removing.contains("a/b:Q8") }
        library.download("a/b:Q2", textOnly: false, token: nil)
        await removal
        try await wait("the end") { library.current == nil && library.waiting.isEmpty }
        let done = try String(contentsOf: folder.appending(path: "opt/splash/libexec/done"), encoding: .utf8).split(separator: "\n").map { $0.split(separator: " ")[0] }
        #expect(done == ["start", "end", "start", "end", "start", "end"] && library.failures.isEmpty)
    }

    /// Splash unlinks the snapshot and leaves the shared file.
    @Test func freesTheSharedFilesSplashLeaves() async throws {
        let cache = try SharedCache(in: folder.appending(path: "hub"))
        try cache.add("a/b", "one", hash: "11aa")
        try cache.add("a/b", "two", hash: "22bb")
        try cache.add("c/d", "deux", hash: "22bb")
        let library = ModelLibrary(runtime: try runtime(python: "rm -r '\(folder.path)/hub/models--a--b/snapshots/'*; echo '{\"event\":\"removed\",\"bytes\":0}'"), cache: HubCache(folder: cache.folder))
        await library.remove("a/b:Q4")
        #expect(library.failures.isEmpty)
        #expect(!cache.has("blobs/11/11aa") && !cache.has("blobs/11/11aa.refs") && !cache.has("models--a--b"))
        #expect(cache.has("blobs/22/22bb") && cache.has("models--c--d/snapshots/r/deux"))
    }

    @Test func keepsEverySharedFileWhenARemovalFails() async throws {
        let cache = try SharedCache(in: folder.appending(path: "hub"))
        try cache.add("a/b", "one", hash: "11aa")
        let library = ModelLibrary(runtime: try runtime(python: "echo no >&2; exit 1"), cache: HubCache(folder: cache.folder))
        await library.remove("a/b")
        #expect(library.failures["a/b"]?.message == "no" && cache.has("models--a--b/snapshots/r/one"))
    }

    /// Splash does not list it, so it does not remove it either.
    @Test func removesWhatSplashDoesNotList() async throws {
        let cache = try SharedCache(in: folder.appending(path: "hub"))
        try cache.add("a/b", "one", hash: "11aa")
        try cache.add("a/b", "two", hash: "22bb")
        try cache.add("c/d", "deux", hash: "22bb")
        let library = ModelLibrary(runtime: try runtime(python: "exit 1"), cache: HubCache(folder: cache.folder))
        await library.removeUnlisted("a/b")
        #expect(library.failures.isEmpty && !cache.has("models--a--b") && !cache.has("blobs/11/11aa"))
        #expect(cache.has("models--c--d/snapshots/r/deux"))
        await library.removeUnlisted("../c")
        #expect(library.failures["../c"] != nil && cache.has("models--c--d/snapshots/r/deux"))
    }

    @Test func keepsWhatItIsUnsureOf() throws {
        let cache = try SharedCache(in: folder.appending(path: "hub")), hub = HubCache(folder: cache.folder), files = FileManager.default
        try cache.add("a/b", "kept", hash: "11aa")
        try cache.add("a/b", "unregistered", hash: "22bb")
        try files.removeItem(at: cache.folder.appending(path: "blobs/22/22bb.refs"))
        try files.removeItem(at: cache.folder.appending(path: "models--a--b/snapshots/r/unregistered"))
        hub.release(["kept", "unregistered", "missing"], of: "a/b")
        #expect(cache.has("models--a--b/snapshots/r/kept") && cache.has("blobs/22/22bb"))
        // Another version of the store.
        try Data("2".utf8).write(to: cache.folder.appending(path: "blobs/.huggingface-shared-blobs"))
        try files.removeItem(at: cache.folder.appending(path: "models--a--b/snapshots/r/kept"))
        hub.release(["kept"], of: "a/b")
        #expect(cache.has("blobs/11/11aa"))
    }

    private func server(_ script: String) throws -> (ServerController, SplashRuntime) {
        let runtime = try runtime(splash: script)
        return (ServerController(log: folder.appending(path: "logs/server.log"), records: folder), runtime)
    }

    @Test func followsAServerToItsEnd() async throws {
        let (server, runtime) = try server(#"""
        trap 'exit 0' TERM
        echo "{\"pid\":$$,\"phase\":\"warming\",\"warmup\":{\"steps_done\":1,\"steps\":2}}" > "\#(folder.path)/serve-9.json"
        sleep 1
        echo "{\"pid\":$$,\"phase\":\"ready\"}" > "\#(folder.path)/serve-9.json"
        while :; do sleep 0.1; done
        """#)
        server.start("a/b", port: 9, settings: ServeSettings(), runtime: runtime)
        try await wait("warm-up") { server.state == .starting(0.5) }
        try await wait("ready") { server.state == .ready }
        #expect(server.isRunning && server.model == "a/b")
        await server.stop()
        try await wait("stopped") { server.state == .stopped && !server.isRunning }
    }

    @Test func takesTheSpeedUpModelOfTheSettings() async throws {
        #expect(SpeedUpModel("o/d-DFlash2") == .repository("o/d-DFlash2") && SpeedUpModel("/m/d") == .folder(URL(filePath: "/m/d")))
        for bad in ["", "d", "--help", "o/../d", "o/d/e", "o/-d"] { #expect(SpeedUpModel(bad) == nil) }
        let files = FileManager.default, home = folder.appending(path: "hub/models--o--d"), draft = home.appending(path: "snapshots/c1")
        try files.createDirectory(at: draft, withIntermediateDirectories: true)
        try files.createDirectory(at: home.appending(path: "refs"), withIntermediateDirectories: true)
        try Data("c1".utf8).write(to: home.appending(path: "refs/main"))
        try Data().write(to: draft.appending(path: "config.json"))
        let cache = HubCache(folder: folder.appending(path: "hub"))
        #expect(SpeedUpModel.repository("o/d").files(in: cache) == nil)
        try Data().write(to: draft.appending(path: "model.safetensors"))
        #expect(SpeedUpModel.repository("o/d").files(in: cache)?.path == draft.path)

        let (server, runtime) = try server(#"echo "$@" > "\#(folder.path)/args"; echo 'error: enough' >&2; exit 1"#)
        var settings = ServeSettings(); settings.speedUpModel = draft.path
        server.start("a/b", port: 9, settings: settings, runtime: runtime)
        try await wait("the end") { server.state == .failed("error: enough") }
        #expect(try String(contentsOf: folder.appending(path: "args"), encoding: .utf8).contains("--draft-model \(draft.path)"))
        #expect(server.missingDraft == nil)
        settings.speedUpModel = "nobody/kanonotan-test-absent"
        server.start("a/b", port: 9, settings: settings, runtime: runtime)
        #expect(!server.isRunning && server.missingDraft == "nobody/kanonotan-test-absent")
    }

    /// Room by the numbers, that other apps hold: Splash then decides, once.
    @Test func startsWithoutTheWholeModelWhereMemoryIsShort() async throws {
        let (server, runtime) = try server(#"""
        case "$*" in *--ple-memory*) echo whole >> "\#(folder.path)/tries"; echo 'error: not enough free memory to start (1 of 2)' >&2; exit 1;; esac
        echo part >> "\#(folder.path)/tries"
        trap 'exit 0' TERM
        echo "{\"pid\":$$,\"phase\":\"ready\"}" > "\#(folder.path)/serve-9.json"
        while :; do sleep 0.1; done
        """#)
        func tries() throws -> String { try String(contentsOf: folder.appending(path: "tries"), encoding: .utf8) }
        server.start("a/b", port: 9, settings: ServeSettings(), hasRoom: true, runtime: runtime)
        try await wait("ready") { server.state == .ready }
        #expect(try tries() == "whole\npart\n")
        await server.stop()
        try await wait("stopped") { !server.isRunning }
        // Asked for by the user, it is never given up.
        var settings = ServeSettings(); settings.wholeInMemory = true
        server.start("a/b", port: 9, settings: settings, hasRoom: true, runtime: runtime)
        try await wait("the refusal") { if case .failed = server.state { true } else { false } }
        #expect(try tries() == "whole\npart\nwhole\n")
    }

    @Test func comparesOneAfterTheOther() async throws {
        // The second one serves, but nothing answers on its port.
        let (server, runtime) = try server(#"""
        echo "$3" >> "\#(folder.path)/started"
        if [ "$3" = a/b ]; then echo 'error: too big' >&2; exit 1; fi
        trap 'exit 0' TERM
        echo "{\"pid\":$$,\"phase\":\"ready\"}" > "\#(folder.path)/serve-9.json"
        while :; do sleep 0.1; done
        """#)
        let comparison = Comparison()
        func models(_ names: String...) -> [(name: String, start: @MainActor () -> Void)] {
            names.map { name in (name, { @MainActor in server.start(name, port: 9, settings: ServeSettings(), runtime: runtime) }) }
        }
        server.start("c/d", port: 9, settings: ServeSettings(), runtime: runtime)
        try await wait("ready") { server.state == .ready }
        comparison.run("Why?", testsTools: true, on: server, models: models("a/b", "c/d"))
        try await wait("the end") { !comparison.isRunning }
        #expect(!server.isRunning && comparison.entries.count == 2 && comparison.entries.first?.step == .failed("error: too big"))
        if case .failed = comparison.entries.last?.step {} else { Issue.record("no failure without an answer") }
        #expect(try String(contentsOf: folder.appending(path: "started"), encoding: .utf8) == "c/d\na/b\nc/d\n")
    }

    /// A server that answers: a/a uses its tools, b/b never does, c/c fails when it gets some, d/d then keeps silent, e/e ends its answer before it stops.
    private func answering(port: Int) throws -> (ServerController, SplashRuntime) {
        let words = Set(ToolTest.questions.flatMap(\.words)).joined(separator: " ")
        let script = #"""
        use strict; use IO::Socket::INET;
        my ($model, $port, $folder) = @ARGV;
        $SIG{TERM} = $model eq 'e/e' ? 'IGNORE' : sub { exit 0 };
        my $server = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => $port, Listen => 5, ReuseAddr => 1) or die;
        open(my $record, '>', "$folder/serve-$port.json"); print $record "{\"pid\":$$,\"phase\":\"ready\"}"; close $record;
        while (1) {
            my $client = $server->accept or next;
            my ($length, $body) = (0, '');
            while (my $line = <$client>) { $length = $1 if $line =~ /^content-length: (\d+)/i; last if $line =~ /^\r?\n$/ }
            read($client, $body, $length) if $length;
            my $last = $model eq 'e/e' && $length;
            sleep 1 if $last;
            my ($code, $message) = (200, '{"content":"Because."}');
            if ($body =~ /"tools"/) {
                sleep 30 if $model eq 'd/d';
                $code = 500 if $model eq 'c/c';
                $message = '{"content":null,"tool_calls":[{"function":{"name":"run_command","arguments":"{\\"command\\":\\"WORDS\\"}"}}]}' if $model eq 'a/a';
            }
            my $answer = $code == 200 ? "{\"choices\":[{\"message\":$message,\"finish_reason\":\"stop\"}]}" : '{"error":{"message":"no tools"}}';
            print $client "HTTP/1.1 $code X\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: " . length($answer) . "\r\n\r\n$answer";
            close $client;
            exit 0 if $last;
        }
        """#.replacing("WORDS", with: words)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(script.utf8).write(to: folder.appending(path: "server.pl"))
        return try server("exec /usr/bin/perl '\(folder.path)/server.pl' \"$3\" \(port) '\(folder.path)'")
    }

    @Test func comparesTheToolsToo() async throws {
        let port = 30_000 + Int.random(in: 0..<10_000)
        let (server, runtime) = try answering(port: port)
        var learned: [String: ToolScore] = [:]
        server.learned = { learned[$0] = $1.tools ?? learned[$0] }
        let comparison = Comparison()
        func run(_ names: [String], testsTools: Bool) {
            comparison.run("Why?", testsTools: testsTools, on: server, models: names.map { name in
                (name, { @MainActor in server.start(name, port: port, settings: ServeSettings(), runtime: runtime) })
            })
        }
        run(["a/a", "b/b", "c/c"], testsTools: true)
        try await wait("the end") { !comparison.isRunning }
        // The answer stays when the test after it fails.
        #expect(comparison.entries.map(\.answer?.text) == ["Because.", "Because.", "Because."])
        #expect(comparison.entries.map(\.step) == [.done, .done, .failed("no tools")])
        let right = ToolScore(right: 20, total: 20), without: ToolScore = { var s = ToolScore(withoutTool: 20, total: 20); s.missed = ToolTest.questions.map(\.text); return s }()
        #expect(comparison.entries.map(\.tools) == [right, without, nil] && learned == ["a/a": right, "b/b": without])
        run(["a/a"], testsTools: false)
        try await wait("the end") { !comparison.isRunning }
        #expect(comparison.entries.map(\.step) == [.done] && comparison.entries.first?.tools == nil)
        server.toolQuestions = [ToolTest.questions[2], ToolQuestion(text: "Which font?", tools: ["read_file"], words: ["nowhere"])]
        run(["a/a"], testsTools: true)
        try await wait("the end") { !comparison.isRunning }
        #expect(comparison.toolQuestions == 2 && comparison.entries.first?.tools?.total == 2 && comparison.entries.first?.tools?.isCustom == true)
        server.toolQuestions = ToolQuestion.standard
        run(["d/d", "a/a"], testsTools: true)
        try await wait("the test") { comparison.entries.first?.step == .testing(done: 0) }
        comparison.cancel()
        try await wait("the cancellation") { !comparison.isRunning }
        #expect(comparison.entries.map(\.step) == [.stopped] && comparison.entries.first?.answer != nil && !server.isRunning)
        // Stopped from the server's page, which lets the answer end: the next model does not start.
        run(["e/e", "a/a"], testsTools: false)
        try await wait("the question") { comparison.entries.first?.step == .answering }
        await server.stop()
        try await wait("the end") { !comparison.isRunning }
        #expect(comparison.entries.map(\.model) == ["e/e"] && comparison.entries.first?.step == .done)
    }

    @Test func answersTheCommand() async throws {
        let port = 30_000 + Int.random(in: 0..<10_000)
        let (server, runtime) = try answering(port: port)
        let comparison = Comparison()
        // Short: the path of a socket holds 103 bytes.
        let socket = URL(filePath: "/tmp/kn-\(UUID().uuidString.prefix(8))/s")
        defer { try? FileManager.default.removeItem(at: socket.deletingLastPathComponent()) }
        try ControlSocket.listen(at: socket) { @MainActor request in
            let models = request.models.map { name in (name: name, start: { @MainActor in server.start(name, port: port, settings: ServeSettings(), runtime: runtime) }) }
            guard request.command == .compare, let task = comparison.run(request.question, testsTools: request.testsTools, on: server, models: models) else {
                return AsyncStream { $0.yield(.refused("no")); $0.finish() }
            }
            return comparison.replies(of: task, question: request.question, names: request.models)
        }
        func mode(_ url: URL) throws -> Int? { try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int }
        #expect(try mode(socket) == 0o600 && mode(socket.deletingLastPathComponent()) == 0o700)
        #expect(throws: ControlSocket.Failure.self) { try ControlSocket.listen(at: socket) { _ in AsyncStream { $0.finish() } } }

        @Sendable func ask(_ request: ControlRequest) async throws -> [ControlReply] {
            try await withCheckedThrowingContinuation { done in
                Thread.detachNewThread {
                    var replies: [ControlReply] = []
                    done.resume(with: Result { try ControlSocket.ask(request, at: socket) { replies.append($0) }; return replies })
                }
            }
        }
        // Its report, with the answers, is longer than a request may be.
        let long = String(repeating: "x", count: ControlSocket.limit - 100)
        await #expect(throws: ControlSocket.Failure.self) { try await ask(ControlRequest(.compare, question: long + long)) }
        let replies = try await ask(ControlRequest(.compare, models: ["a/a", "c/c"], question: long))
        guard case .comparison(let report)? = replies.last else { Issue.record("no report"); return }
        #expect(replies.first == .step("a/a: starting") && report.question == long && !report.isDone)
        #expect(report.models.map(\.result) == [.done, .failed] && report.models.map(\.error) == [nil, "no tools"])
        #expect(report.models.map(\.answer) == ["Because.", "Because."] && report.models[0].tools?.right == 20 && report.models[1].tools == nil)
        #expect(try await ask(ControlRequest(.models)) == [.refused("no")])

        // The caller leaves: its comparison ends, and the server with it.
        struct Leaving: Error {}
        let left = Task.detached { try ControlSocket.ask(ControlRequest(.compare, models: ["d/d", "a/a"], question: "Why?"), at: socket) { _ in throw Leaving() } }
        await #expect(throws: Leaving.self) { try await left.value }
        try await wait("the end") { !comparison.isRunning && !server.isRunning }
        #expect(!comparison.isRunning && !server.isRunning && !comparison.entries.contains { $0.model == "a/a" })
    }

    @Test func endsAComparison() async throws {
        let (server, runtime) = try server("trap 'exit 0' TERM; while :; do sleep 0.1; done")
        let comparison = Comparison()
        let models: [(name: String, start: @MainActor () -> Void)] = ["a/b", "c/d"].map { name in (name, { @MainActor in server.start(name, port: 9, settings: ServeSettings(), runtime: runtime) }) }
        comparison.run("Why?", testsTools: true, on: server, models: models)
        try await wait("a start") { server.isRunning }
        comparison.cancel()
        await comparison.ending()
        #expect(!comparison.isRunning && !server.isRunning && comparison.entries.isEmpty)
        // Stopped from the server's page.
        comparison.run("Why?", testsTools: true, on: server, models: models)
        try await wait("a start") { server.isRunning }
        await server.stop()
        try await wait("the end") { !comparison.isRunning }
        #expect(!server.isRunning && comparison.entries.map(\.step) == [.stopped])
    }

    @Test func tellsWhyAServerFailed() async throws {
        let (recorded, runtime) = try server(#"echo "{\"pid\":$$,\"phase\":\"failed\",\"failure\":{\"kind\":\"model\",\"message\":\"too big\"}}" > "\#(folder.path)/serve-9.json"; exit 1"#)
        recorded.start("a/b", port: 9, settings: ServeSettings(), runtime: runtime)
        try await wait("the record") { recorded.state == .failed("too big") }
    }

    /// The record is then another server's.
    @Test func readsTheLogWhereAnotherServerHoldsThePort() async throws {
        let (refused, runtime) = try server(#"echo '{"pid":1,"phase":"ready"}' > "\#(folder.path)/serve-9.json"; echo 'error: Splash is already serving' >&2; echo bye; exit 1"#)
        refused.start("a/b", port: 9, settings: ServeSettings(), runtime: runtime)
        try await wait("the log") { refused.state == .failed("error: Splash is already serving") }
    }
}

/// A cache as Hugging Face's tools of 2026 lay it out.
private struct SharedCache {
    let folder: URL
    private let files = FileManager.default

    init(in folder: URL) throws {
        self.folder = folder
        try files.createDirectory(at: folder.appending(path: "blobs"), withIntermediateDirectories: true)
        try Data("1\n".utf8).write(to: folder.appending(path: "blobs/.huggingface-shared-blobs"))
    }

    func add(_ repository: String, _ name: String, hash: String) throws {
        let model = "models--" + repository.replacing("/", with: "--"), shared = "blobs/\(hash.prefix(2))"
        for path in [shared, model + "/blobs", model + "/snapshots/r"] {
            try files.createDirectory(at: folder.appending(path: path), withIntermediateDirectories: true)
        }
        try Data("x".utf8).write(to: folder.appending(path: "\(shared)/\(hash)"))
        let register = folder.appending(path: "\(shared)/\(hash).refs")
        let links = (try? String(contentsOf: register, encoding: .utf8)) ?? ""
        try Data((links + "\(model)/blobs/\(name)\n").utf8).write(to: register)
        try files.createSymbolicLink(atPath: folder.appending(path: "\(model)/blobs/\(name)").path, withDestinationPath: "../../\(shared)/\(hash)")
        try files.createSymbolicLink(atPath: folder.appending(path: "\(model)/snapshots/r/\(name)").path, withDestinationPath: "../../blobs/\(name)")
    }

    /// Follows links: a link to nothing does not count.
    func has(_ path: String) -> Bool { files.fileExists(atPath: folder.appending(path: path).path) }
}
