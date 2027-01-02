import Foundation
import Testing
@testable import KanonotanKit

private func file(_ path: String, _ size: Int64 = 1) -> HubFile { HubFile(path: path, size: size) }
private let gib: Int64 = 1 << 30

@Suite struct Decoding {
    @Test func readsAGatedMLXModel() throws {
        let model = try HubDecoding.model(Data(#"{"id":"a/b","gated":"auto","downloads":5,"lastModified":"2026-04-16T16:32:41.000Z","tags":["MLX"],"config":{"model_type":"qwen3_5_moe"},"cardData":{"base_model":"q/b"}}"#.utf8))
        #expect(model.gate == .automatic && model.format == .mlx && model.downloads == 5 && model.likes == 0)
        #expect(model.architecture == "qwen3_5_moe" && model.baseModels == ["q/b"] && model.owner == "a" && model.name == "b")
        #expect(model.lastModified == Date(timeIntervalSince1970: 1_776_357_161))
    }

    @Test func toleratesOddFields() throws {
        let models = try HubDecoding.models(Data(#"[{"id":"a/b","gated":true,"downloads":"x","tags":null,"config":{"model_type":null},"gguf":{"architecture":"qwen35moe","context_length":262144},"cardData":{"base_model":["x/y","z/w"]}},{"downloads":3},{"id":"c/d","gated":false,"lastModified":"2026-04-16T16:32:41Z"},7]"#.utf8))
        #expect(models.map(\.id) == ["a/b", "c/d"])
        #expect(models[0].gate == .manual && models[0].downloads == 0 && models[0].architecture == "qwen35moe" && models[0].contextLength == 262144)
        #expect(models[0].baseModels == ["x/y", "z/w"] && models[1].gate == .open && models[1].lastModified != nil)
        #expect(throws: (any Error).self) { try HubDecoding.models(Data(#"{"error":"x"}"#.utf8)) }
        #expect(throws: (any Error).self) { try HubDecoding.model(Data("{}".utf8)) }
    }

    @Test func prefersTheRealSizeOfLargeFiles() throws {
        let files = try HubDecoding.files(Data(#"[{"type":"directory","path":"x"},{"type":"file","path":"m.safetensors","size":130,"lfs":{"size":5000000000}},{"type":"file","path":"config.json","size":9}]"#.utf8))
        #expect(files == [file("m.safetensors", 5_000_000_000), file("config.json", 9)])
        #expect(HubDecoding.weightBytes(files) == 5_000_000_000)
    }

    @Test func groupsVariants() {
        let variants = HubDecoding.variants([
            file("Qwen3.6-35B-A3B-UD-Q4_K_M.gguf", 22), file("BF16/Model-BF16-00002-of-00002.gguf", 30),
            file("BF16/Model-BF16-00001-of-00002.gguf", 40), file("model.q8_0.gguf", 25), file("mmproj-F16.gguf"), file("Model-mmproj-BF16.gguf"),
            file("imatrix_unsloth.gguf"), file("MTP/x-Q4_0.gguf"), file("Bonsai-PQ2_0.gguf", 5), file("Custom.gguf", 3), file("README.md"),
            file("m-UD-IQ2_XXS.gguf", 9),
        ])
        #expect(variants.map(\.name) == ["Custom", "PQ2_0", "UD-IQ2_XXS", "UD-Q4_K_M", "Q8_0", "BF16"])
        #expect(variants.last?.size == 70 && variants.last?.files.first?.path == "BF16/Model-BF16-00001-of-00002.gguf")
    }
}

@Suite struct Fitting {
    /// Qwen3.6-35B-A3B: 10 of its 40 layers have a KV cache.
    private let qwen = ModelShape(attentionLayers: 10, keyValueHeads: 2, headDimension: 256, maximumContext: 262_144)

    @Test func readsAHybridConfiguration() {
        let types = (0..<40).map { $0 % 4 == 3 ? "\"full_attention\"" : "\"linear_attention\"" }.joined(separator: ",")
        let shape = ModelShape(configuration: Data("{\"num_hidden_layers\":1,\"text_config\":{\"num_hidden_layers\":40,\"num_key_value_heads\":2,\"num_attention_heads\":16,\"head_dim\":256,\"max_position_embeddings\":262144,\"layer_types\":[\(types)]}}".utf8))
        #expect(shape == qwen)
        #expect(qwen.cacheBytesPerToken(.int8) == 10_240 && qwen.cacheBytesPerToken(.bf16) == 20_480)
    }

    @Test func readsASingleKeyValueHead() {
        let shape = ModelShape(configuration: Data(#"{"num_hidden_layers":1,"num_key_value_heads":1,"num_attention_heads":4,"hidden_size":64}"#.utf8))
        #expect(shape == ModelShape(attentionLayers: 1, keyValueHeads: 1, headDimension: 16, maximumContext: nil, width: 64))
        #expect(ModelShape(configuration: Data(#"{"num_hidden_layers":true,"num_attention_heads":4,"hidden_size":64}"#.utf8)) == nil)
        #expect(ModelShape(configuration: Data("[]".utf8)) == nil)
    }

    @Test func judgesTheModelMeasuredOnA36GBMac() {
        let limit: Int64 = 30_150_672_384
        let fit = MemoryFit.evaluate(weights: 20_400_000_000, shape: qwen, context: 131_072, precision: .int8, limit: limit)
        #expect(fit.verdict == .comfortable && fit.cache == 1_342_177_280 && fit.largestContext == 262_144)
        #expect(MemoryFit.evaluate(weights: 24 * gib, shape: qwen, context: 65_536, precision: .int8, limit: limit).verdict == .tight)
        #expect(MemoryFit.evaluate(weights: 35 * gib, shape: qwen, context: 1024, precision: .int8, limit: limit).verdict == .tooLarge)
        #expect(MemoryFit.evaluate(weights: 35 * gib, shape: qwen, context: 1024, precision: .int8, limit: limit).largestContext == 0)
    }

    @Test func handlesUnknownAndExtremeValues() {
        #expect(MemoryFit.evaluate(weights: 0, shape: qwen, context: 1, precision: .int8, limit: gib).verdict == .unknown)
        let blind = MemoryFit.evaluate(weights: 6 * gib, shape: nil, context: 1, precision: .int8, limit: 10 * gib)
        #expect(blind.verdict == .tight && blind.cache == nil && blind.largestContext == nil)
        let huge = MemoryFit.evaluate(weights: .max, shape: qwen, context: .max, precision: .bf16, limit: .max)
        #expect(huge.required == .max)
        let edge = MemoryFit.evaluate(weights: gib, shape: ModelShape(attentionLayers: 1, keyValueHeads: 1, headDimension: 1, maximumContext: nil), context: -5, precision: .int8, limit: 3 * gib + 2 * 1500)
        #expect(edge.cache == 0 && edge.largestContext == 1024)
    }
}

@Suite struct Settings {
    private let port = 8000

    @Test func givesNoOptionByDefault() {
        #expect(ServeSettings().arguments(model: "a/b", port: port) == ["serve", "--model", "a/b", "--port", "8000", "--no-webui", "--allowed-host", "host.lima.internal", "--served-model-name", "kanonotan", "--announce-served-name"])
        #expect(ServeSettings().problems.isEmpty)
    }

    @Test func writesEveryOptionInOrder() {
        var s = ServeSettings()
        s.context = 131072; s.memoryLimitGB = 28; s.cachePrecision = "bf16"; s.concurrentRequests = 2; s.textOnly = true
        s.wholeInMemory = true; s.neuralEngine = false; s.idleReleaseMinutes = 0; s.diskCacheGB = 0
        s.temperature = 0.6; s.topP = 1; s.topK = 20; s.minP = 0.00001; s.reasoningEffort = "low"; s.thinkingBudget = 4096
        #expect(s.arguments(model: "m", port: 1).dropFirst(11) == ["--max-context", "131072", "--max-memory", "28G", "--kv-format", "bf16",
            "--max-concurrent-requests", "2", "--language-only", "--expert-memory", "off", "--ple-memory", "off", "--disable-ane", "--idle-release", "off",
            "--max-cache-disk", "0", "--sampling-default", "temperature=0.6", "--sampling-default", "top_p=1", "--sampling-default", "top_k=20",
            "--sampling-default", "min_p=0.00001", "--default-reasoning-effort", "low", "--thinking-token-budget", "4096"])
    }

    @Test func leavesOutBadValues() {
        var s = ServeSettings()
        s.context = 10; s.temperature = .nan; s.topP = 0; s.reasoningEffort = "--help"; s.cachePrecision = "x"; s.memoryLimitGB = 3
        #expect(s.problems == [.context, .temperature, .topP, .reasoningEffort, .cachePrecision, .memoryLimit])
        #expect(s.arguments(model: "m", port: 1).count == 11)
    }

    @Test func keepsSettingsPerModel() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "sub/settings.json")
        var s = ServeSettings(); s.context = 65536
        let store = SettingsStore(file: url)
        try await store.save(s, for: "a/b")
        try await store.save(ServeSettings(), for: "c/d")
        #expect(await SettingsStore(file: url).settings(for: "a/b") == s)
        #expect(await SettingsStore(file: url).models() == ["a/b"])
        #expect(await store.settings(for: "c/d") == ServeSettings())
        try Data(#"{"version":1,"models":{"o/ld":{"context":2048,"future":1}}}"#.utf8).write(to: url)
        #expect(await SettingsStore(file: url).settings(for: "o/ld").context == 2048)
        // Before 0.7, a no was only the absence of a yes.
        try Data(#"{"version":1,"models":{"y/es":{"expertsInMemory":true},"n/o":{"expertsInMemory":false,"context":2048}}}"#.utf8).write(to: url)
        let old = SettingsStore(file: url)
        #expect(await old.settings(for: "y/es").wholeInMemory == true)
        #expect(await old.settings(for: "n/o").wholeInMemory == nil)
        var no = ServeSettings(); no.wholeInMemory = false
        try await old.save(no, for: "n/o")
        #expect(await SettingsStore(file: url).settings(for: "n/o").wholeInMemory == false)
        try Data("broken".utf8).write(to: url)
        let damaged = SettingsStore(file: url)
        #expect(await damaged.models().isEmpty)
        try await damaged.save(s, for: "x/y")
        #expect(try String(contentsOf: URL(filePath: url.path + ".damaged"), encoding: .utf8) == "broken")
        try await damaged.reset("x/y")
        #expect(await SettingsStore(file: url).models().isEmpty)
    }
}

@Suite struct Hub {
    private func client(token: String? = "secret", status: Int = 200, header: [String: String] = [:], body: String = "[]",
                        seen: @escaping @Sendable (URLRequest) -> Void = { _ in }) -> HubClient {
        HubClient(token: token) { request in
            seen(request)
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: header)!)
        }
    }

    @Test func sendsTheTokenInTheHeaderOnly() async throws {
        _ = try await client(seen: { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
            #expect(request.url?.host() == "huggingface.co" && request.url?.scheme == "https")
            #expect(request.url?.absoluteString.contains("secret") == false)
        }).search("qwen & co")
        _ = try await client(token: nil, seen: { #expect($0.value(forHTTPHeaderField: "Authorization") == nil) }).search("x")
    }

    @Test func dropsTheTokenOnOtherHosts() throws {
        var request = URLRequest(url: try #require(URL(string: "https://cdn.example.com/f")))
        request.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        #expect(HubClient.Redirects.cleaned(request)?.value(forHTTPHeaderField: "Authorization") == nil)
        request.url = URL(string: "https://huggingface.co/f")
        request.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        #expect(HubClient.Redirects.cleaned(request)?.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
        request.url = URL(string: "http://huggingface.co/f")
        #expect(HubClient.Redirects.cleaned(request) == nil)
    }

    @Test func tellsErrorsApart() async {
        await #expect(throws: HubError.gated) { try await client(status: 401, header: ["X-Error-Code": "GatedRepo"]).checkAccess("a/b") }
        await #expect(throws: HubError.unauthorized) { try await client(status: 401).account() }
        await #expect(throws: HubError.rateLimited) { try await client(status: 429).search("x") }
        for id in ["", "a", "a/b/c", "../b", "a/..", "a/b?x=1", "a b/c"] {
            await #expect(throws: HubError.invalidID) { try await client().model(id) }
        }
    }

    @Test func namesVariantsAsSplashDoes() {
        func selectors(_ paths: String...) -> [String?] { HubDecoding.variants(paths.enumerated().map { HubFile(path: $1, size: Int64($0)) }).map(\.selector) }
        #expect(selectors("Bonsai-27B-PQ2_0.gguf", "Bonsai-27B-PQ2_0-mtp.gguf", "Bonsai-27B-PTQ1_0.gguf") == ["PQ2_0", "PQ2_0-mtp", "PTQ1_0"])
        #expect(selectors("tuned-model.gguf", "mmproj-BF16.gguf") == [nil])
        #expect(selectors("tuned-Q4_K_M.gguf") == ["Q4_K_M"])
        // Two models in one folder are never one, even of one quantization.
        #expect(selectors("One-7B-Q4_K_M.gguf", "Two-8B-Q4_K_M.gguf", "Two-8B-Q8_0.gguf") == ["One-7B-Q4_K_M", "Two-8B-Q4_K_M", "Q8_0"])
    }

    @Test func knowsWhatSplashLoads() throws {
        func loads(_ json: String) throws -> Bool? { try EngineSupport.loads(HubDecoding.model(Data(json.utf8))) }
        #expect(try loads(#"{"id":"a/b","tags":["mlx"],"config":{"model_type":"qwen3_5_moe_text"}}"#) == true)
        #expect(try loads(#"{"id":"a/b","tags":["gguf"],"gguf":{"architecture":"llama"}}"#) == false)
        #expect(try loads(#"{"id":"a/b","tags":["gguf"]}"#) == nil)
        #expect(try loads(#"{"id":"a/b","config":{"model_type":"qwen3_5"}}"#) == false)
        #expect(try loads(#"{"id":"a/b","tags":["mlx"],"config":{"model_type":"nemochonk"}}"#) == false)
        #expect(try loads(#"{"id":"a/b","tags":["gguf"],"gguf":{"architecture":"nemochonk"}}"#) == true)
        #expect(try loads(#"{"id":"a/b","tags":["mlx"],"config":{"model_type":"mistral_large5"}}"#) == true)
        // The same architecture: the 27B loads, a 4B does not.
        let model = try HubDecoding.model(Data(#"{"id":"a/b","tags":["gguf"],"gguf":{"architecture":"qwen35"}}"#.utf8))
        func shape(_ width: Int?) -> ModelShape { ModelShape(attentionLayers: 16, keyValueHeads: 8, headDimension: 128, maximumContext: nil, width: width) }
        #expect(EngineSupport.loads(model, shape: shape(5120)) == true && EngineSupport.loads(model, shape: shape(2560)) == false)
        #expect(EngineSupport.loads(model, shape: shape(nil)) == true && EngineSupport.loads(model) == true)
    }

    @Test func knowsTheFormatsSplashReads() {
        for name in ["PQ2_0", "PQ2_0-mtp", "Q2_0", "UD-Q4_K_XL", "UD-IQ1_M", "Q4_0", "IQ4_NL", "MXFP4_MOE", "BF16", "tuned-model"] { #expect(EngineSupport.reads(variant: name)) }
        for name in ["PTQ1_0", "PTQ1_0-mtp", "TQ1_0", "Qwen3.6-27B-TQ3_4S", "Q4_0_4_4", "IQ4_NL_4_4", "F32"] { #expect(!EngineSupport.reads(variant: name)) }
        // The name is the same, the weights are not.
        #expect(!EngineSupport.reads(variant: "Q2_0", isRotated: true) && !EngineSupport.reads(variant: "Q2_0-mtp", isRotated: true))
        #expect(EngineSupport.reads(variant: "PQ2_0-mtp", isRotated: true))
        #expect(EngineSupport.mayBeRotated(variant: "Q2_0-mtp") && !EngineSupport.mayBeRotated(variant: "PQ2_0") && !EngineSupport.mayBeRotated(variant: "UD-Q2_K_XL"))
    }

    @Test func readsOnlyTheStartOfAFile() async throws {
        let file = HubFile(path: "sub/a b-Q2_0.gguf", size: 7_000_000_000)
        let rotated = client(status: 206, body: "GGUF…prism.hadamard.inverse_weight_names…", seen: { request in
            #expect(request.value(forHTTPHeaderField: "Range") == "bytes=0-262143")
            #expect(request.url?.path() == "/a/b/resolve/main/sub/a%20b-Q2_0.gguf")
        })
        #expect(try await rotated.isRotated(file, of: "a/b"))
        #expect(try await client(status: 206, body: "GGUF").isRotated(file, of: "a/b") == false)
    }
}
