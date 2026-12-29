import Foundation
import Testing
@testable import KanonotanKit

@Suite struct Facts {
    private let dense = Data(#"{"text_config":{"hidden_size":5120,"num_hidden_layers":64,"num_attention_heads":24,"num_key_value_heads":4,"head_dim":256,"intermediate_size":17408}}"#.utf8)
    private let experts = Data(#"{"text_config":{"hidden_size":2048,"num_hidden_layers":40,"num_attention_heads":16,"num_key_value_heads":2,"head_dim":256,"num_experts":256,"num_experts_per_tok":8,"moe_intermediate_size":512,"shared_expert_intermediate_size":512}}"#.utf8)

    @Test func estimatesWhatWasMeasured() throws {
        let slow = try #require(AgentWait(shape: ModelShape(configuration: dense), gpuCores: 14))
        let fast = try #require(AgentWait(shape: ModelShape(configuration: experts), gpuCores: 14))
        #expect((70...95).contains(slow.tokensPerSecond) && (500...700).contains(fast.tokensPerSecond))
        #expect(slow.level == .slow && fast.level == .fast && !slow.isMeasured)
        #expect(try #require(AgentWait(shape: ModelShape(configuration: dense), gpuCores: 40)).level == .fair)
        // Experts whose size is not stated: no guess.
        var half = try #require(String(data: experts, encoding: .utf8))
        half.replace(#""moe_intermediate_size":512,"#, with: "")
        #expect(AgentWait(shape: ModelShape(configuration: Data(half.utf8)), gpuCores: 14) == nil)
        #expect(AgentWait(shape: ModelShape(configuration: dense), gpuCores: nil) == nil && AgentWait(measured: 0) == nil)
        #expect(AgentWait(measured: 100)?.seconds(for: 26_500) == 265)
    }

    @Test func readsTheReasoningOfAServer() {
        func read(_ text: String) -> Reasoning? { Reasoning(models: Data(#"{"data":[{"id":"a","reasoning":\#(text)}]}"#.utf8)) }
        #expect(read(#"{"thinks":true,"efforts":["low","medium","xhigh"],"default":"xhigh","off":true}"#)?.choices == ["none", "low", "medium", "xhigh"])
        #expect(read(#"{"thinks":null,"efforts":[],"default":null,"off":false}"#)?.choices == [])
        #expect(read(#"{"thinks":true,"efforts":["low","dreamy"],"default":null,"off":null}"#) == Reasoning(efforts: ["low"], canTurnOff: false))
        #expect(read("null") == nil && Reasoning(models: Data()) == nil)
    }

    @Test func knowsTheFamilies() {
        #expect(Reasoning(architecture: "qwen35", name: "unsloth/Qwen3.8-27B-GGUF")?.usual == "xhigh")
        #expect(Reasoning(architecture: "qwen3_5_moe_text", name: "a/Qwen3.6-35B-A3B")?.choices == ["none"])
        #expect(Reasoning(architecture: "flint", name: "a/Flint")?.choices == [])
        #expect(Reasoning(architecture: "muse-glimmer", name: "x")?.canTurnOff == false)
        #expect(Reasoning(architecture: "qwen35", name: "prism-ml/Ternary-Bonsai") == nil && Reasoning(architecture: nil, name: "Qwen3.8") == nil)
    }

    @Test func passesOnlyEffortsTheModelKnows() throws {
        var settings = ServeSettings()
        settings.reasoningEffort = "max"
        #expect(settings.problems.isEmpty && settings.arguments(model: "a/b", port: 1).suffix(2) == ["--default-reasoning-effort", "max"])
        settings.effortForAll = true
        #expect(settings.arguments(model: "a/b", port: 1).suffix(2) == ["--reasoning-effort", "max"])
        #expect(settings.suiting(nil) == settings && settings.suiting(Reasoning(efforts: ["max"], canTurnOff: false)) == settings)
        #expect(settings.suiting(Reasoning(efforts: [], canTurnOff: false)) == ServeSettings())
        #expect(try JSONDecoder().decode(ServeSettings.self, from: JSONEncoder().encode(settings)) == settings)
        #expect(try JSONDecoder().decode(ServeSettings.self, from: Data(#"{"reasoningEffort":"low"}"#.utf8)).effortForAll == false)
    }

    @Test func readsTheSpeeds() {
        let status = ServerStatus(Data(#"{"metrics":{"prefill_tokens_per_second":601.5,"prefill_input_tokens":4000,"decode_output_tokens":300,"drafted_tokens":10,"draft_acceptance_rate":0.57}}"#.utf8))
        #expect(status?.readingTokensPerSecond == 601.5 && status?.tokensRead == 4000 && status?.tokensWritten == 300 && status?.keptProposals == 0.57)
        func onDisk(_ text: String) -> Int64? { ServerStatus(Data(text.utf8))?.bytesOnDisk }
        #expect(onDisk("{}") == nil && onDisk(#"{"streamed_table":null,"streamed_experts":null}"#) == 0)
        #expect(onDisk(#"{"streamed_table":{"table_bytes":1000,"cache_bytes":10},"streamed_experts":{"experts":8,"resident":6,"slot_bytes":50}}"#) == 1100)
        #expect(ServerStatus(Data(#"{"metrics":{"drafted_tokens":0,"draft_acceptance_rate":0}}"#.utf8))?.keptProposals == nil)
    }

    @Test func readsTheNeuralEngine() {
        func read(_ text: String) -> ServerStatus? { ServerStatus(Data(#"{"ane_ffn":\#(text)}"#.utf8)) }
        #expect(read(#"{"state":"split","split_commands":0,"reason":""}"#)?.neuralEngine == .waiting)
        #expect(read(#"{"state":"split","split_commands":12}"#)?.neuralEngine == .helping)
        #expect(read(#"{"state":"off","reason":"mixture of experts"}"#)?.neuralEngineReason == "mixture of experts")
        #expect(read(#"{"state":"stopped"}"#)?.neuralEngine == .stopped && read(#"{"state":"new"}"#)?.neuralEngine == nil && read("null")?.neuralEngine == nil)
    }

    @Test @MainActor func preparesTheSpeedTest() throws {
        let one = try #require(JSONSerialization.jsonObject(with: ServerController.speedTest(model: "a/b")) as? [String: Any])
        let two = try #require(JSONSerialization.jsonObject(with: ServerController.speedTest(model: "a/b")) as? [String: Any])
        #expect(one["model"] as? String == "a/b" && one["max_tokens"] as? Int == 256)
        #expect(one["cache_salt"] as? String != two["cache_salt"] as? String)
        #expect(ServerController.message(in: Data(#"{"error":{"message":"too long"}}"#.utf8)) == "too long")
        #expect(ServerController.message(in: Data("oops".utf8)) == "oops")
    }

    @Test @MainActor func measuresBetweenTwoReadings() throws {
        // 100 tokens at 10/s, then 200 more at 40/s: 300 in 15 s.
        #expect(try abs(#require(ServerController.speed(from: (100, 10), to: (300, 20))) - 40) < 0.001)
        #expect(ServerController.speed(from: (0, nil), to: (300, 20)) == 20)
        #expect(ServerController.speed(from: (300, 20), to: (300, 20)) == nil && ServerController.speed(from: (0, nil), to: (0, nil)) == nil)
    }

    @Test func offersToInstallSplash() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(SplashRuntime.homebrew(in: [folder.path]) == nil)
        let bin = folder.appending(path: "it's/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data("#!/bin/sh\necho \"$@\"\n".utf8).write(to: bin.appending(path: "brew"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appending(path: "brew").path)
        let brew = try #require(SplashRuntime.homebrew(in: ["/nowhere", folder.appending(path: "it's").path]))
        let script = try SplashRuntime.writeInstaller(in: folder, homebrew: brew)
        let process = Process(), output = Pipe()
        (process.executableURL, process.standardOutput) = (script, output)
        try process.run()
        process.waitUntilExit()
        #expect(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == "install incoai/tap/splash\n")
    }

    @Test func judgesToolCalls() throws {
        func judge(_ message: String, _ index: Int) -> ToolTest.Outcome? {
            ToolTest.outcome(of: Data(#"{"choices":[{"message":\#(message)}]}"#.utf8), to: ToolTest.questions[index])
        }
        func call(_ name: String, _ arguments: String) -> String {
            let quoted = String(decoding: try! JSONEncoder().encode(arguments), as: UTF8.self)
            return #"{"content":null,"tool_calls":[{"function":{"name":"\#(name)","arguments":\#(quoted)}}]}"#
        }
        #expect(judge(call("read_file", #"{"path":"./config/app.yaml"}"#), 0) == .right)
        #expect(judge(call("run_command", #"{"command":"head -45 config/app.yaml"}"#), 0) == .right)
        #expect(judge(call("read_file", #"{"path":"app.yaml"}"#), 0) == .wrong && judge(call("fetch_page", #"{"url":"config/app.yaml"}"#), 0) == .wrong)
        #expect(judge(call("read_file", #"{"path":"config/app.yaml""#), 0) == .wrong)
        #expect(judge(#"{"content":"Here are the first 45 lines"}"#, 0) == .withoutTool && judge(#"{"content":"x","tool_calls":[]}"#, 0) == .withoutTool)
        #expect(judge(call("write_file", #"{"path":"salut.txt","content":"Bonjour"}"#), 15) == .right)
        #expect(ToolTest.outcome(of: Data("{}".utf8), to: ToolTest.questions[0]) == nil)
    }

    @Test func keepsTheQuestionsOfTheUser() throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString).appending(path: "tools.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        #expect(ToolQuestion.load(from: file) == nil)
        try ToolQuestion.save(ToolQuestion.standard, to: file)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let mine = ToolQuestion(text: " Which colour? \n", tools: ["read_file"], words: [" a.css ", "", "b"]).trimmed
        #expect(mine.text == "Which colour?" && mine.words == ["a.css", "b"] && mine.isUsable)
        #expect(!ToolQuestion(text: "Why?").isUsable && !ToolQuestion(text: " ", tools: ["read_file"]).isUsable && !ToolQuestion(text: "Why?", tools: ["other"]).isUsable)
        try ToolQuestion.save([mine, ToolQuestion()], to: file)
        #expect(ToolQuestion.load(from: file) == [mine])
        try ToolQuestion.save(ToolQuestion.standard, to: file)
        #expect(ToolQuestion.load(from: file) == nil)
        // Scores and history from before.
        #expect(try JSONDecoder().decode(ToolScore.self, from: Data(#"{"right":1,"withoutTool":0,"total":20}"#.utf8)).isCustom == nil)
    }

    @Test func asksWithTools() throws {
        #expect(ToolTest.questions.count == 20)
        let names: Set = ["read_file", "write_file", "list_folder", "search_text", "run_command", "fetch_page"]
        for question in ToolTest.questions {
            #expect(!question.tools.isEmpty && question.tools.isSubset(of: names))
            let body = try #require(JSONSerialization.jsonObject(with: ToolTest.request(question, model: "a/b")) as? [String: Any])
            #expect((body["tools"] as? [Any])?.count == names.count)
        }
        #expect(ToolScore(right: 19, total: 20).isReliable && !ToolScore(right: 18, total: 20).isReliable && !ToolScore().isReliable)
        // Facts kept by an earlier version.
        #expect(try JSONDecoder().decode(ModelFacts.self, from: Data(#"{"reading":9}"#.utf8)) == ModelFacts(reading: 9))
    }

    @Test func marksMTPVariants() {
        let variants = HubDecoding.variants(["B-27B-PQ2_0.gguf", "B-27B-PQ2_0-mtp.gguf", "B-27B-Q2_0.gguf"].map { HubFile(path: $0, size: 1) })
        #expect(Set(variants.filter(\.hasMTP).map(\.name)) == ["PQ2_0-mtp"] && variants.count == 3)
    }
}

@Suite struct ClientMistakes {
    @Test func readsTheLog() {
        func read(_ text: String) -> ClientMistake? { ClientMistake(line: "2026-12-29 12:58:11 " + text) }
        #expect(read("Error · model_not_found · POST /v1/chat/completions") == .model)
        #expect(read("Error · not_found_error · POST /v1/messages") == .model)
        #expect(read("Error · not_found · POST /chat/completions") == .address("/chat/completions"))
        #expect(read("Error · not_found · POST /v1/v1/messages") == .address("/v1/v1/messages"))
        #expect(read("Error · request 4 · context_length_exceeded · POST /v1/chat/completions") == nil)
        #expect(read("Error · not_found · POST /api/show") == nil)
        #expect(read("Done · request 1 · input 16 · cached 0") == nil)
    }

    @Test func readsOnlyWhatIsNew() throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("one\ntw".utf8).write(to: file)
        var lines = NewLines(of: file)
        #expect(lines.read() == ["one"] && lines.read() == [])
        try Data("one\ntwo\nthrée\n".utf8).write(to: file)
        #expect(lines.read() == ["two", "thrée"] && lines.read() == [])
    }
}
