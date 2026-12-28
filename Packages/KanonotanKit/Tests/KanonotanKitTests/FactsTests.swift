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

    @Test func marksMTPVariants() {
        let variants = HubDecoding.variants(["B-27B-PQ2_0.gguf", "B-27B-PQ2_0-mtp.gguf", "B-27B-Q2_0.gguf"].map { HubFile(path: $0, size: 1) })
        #expect(Set(variants.filter(\.hasMTP).map(\.name)) == ["PQ2_0-mtp"] && variants.count == 3)
    }
}
