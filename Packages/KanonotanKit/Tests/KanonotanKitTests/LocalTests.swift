import Foundation
import Synchronization
import Testing
@testable import KanonotanKit

/// Writes GGUF headers, byte by byte.
private struct GGUF {
    var pairs: [Data] = []
    var tensors: [(name: String, type: UInt32)] = []
    static func number<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
    static func string(_ text: String) -> Data { number(UInt64(text.utf8.count)) + Data(text.utf8) }
    mutating func text(_ key: String, _ value: String) { pairs.append(Self.string(key) + Self.number(UInt32(8)) + Self.string(value)) }
    mutating func int(_ key: String, _ value: UInt32) { pairs.append(Self.string(key) + Self.number(UInt32(4)) + Self.number(value)) }
    mutating func ints(_ key: String, _ values: [Int32]) {
        pairs.append(Self.string(key) + Self.number(UInt32(9)) + Self.number(UInt32(5)) + Self.number(UInt64(values.count)) + values.reduce(into: Data()) { $0 += Self.number($1) })
    }
    mutating func texts(_ key: String, _ values: [String]) {
        var all = Self.string(key) + Self.number(UInt32(9)) + Self.number(UInt32(8)) + Self.number(UInt64(values.count))
        for value in values { all += Self.string(value) }
        pairs.append(all)
    }
    func data(version: UInt32 = 3, count: UInt64? = nil) -> Data {
        Data("GGUF".utf8) + Self.number(version) + Self.number(UInt64(tensors.count)) + Self.number(count ?? UInt64(pairs.count)) + pairs.reduce(into: Data()) { $0 += $1 }
            + tensors.reduce(into: Data()) { $0 += Self.string($1.name) + Self.number(UInt32(2)) + Self.number(UInt64(8)) + Self.number(UInt64(4)) + Self.number($1.type) + Self.number(UInt64(0)) }
    }
    static func qwen(_ width: UInt32 = 5120, padding: Int = 0, types: [UInt32] = [], isRotated: Bool = false) -> Data {
        var file = GGUF()
        file.tensors = types.enumerated().map { ($0 == 0 ? "token_embd.weight" : "blk.\($0).ffn_up.weight", $1) }
        if isRotated { file.texts("prism.hadamard.inverse_weight_names", ["token_embd.weight"]) }
        file.text("general.architecture", "qwen35")
        file.int("qwen35.block_count", 64); file.int("qwen35.embedding_length", width); file.int("qwen35.attention.head_count", 40)
        file.int("qwen35.attention.head_count_kv", 8); file.int("qwen35.attention.key_length", 128); file.int("qwen35.context_length", 262_144)
        return file.data() + Data(repeating: 7, count: padding)
    }
}

@Suite final class Local: Sendable {
    let root = FileManager.default.temporaryDirectory.appending(path: "local-" + UUID().uuidString).resolvingSymlinksInPath()

    init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: root) }

    @discardableResult private func write(_ path: String, _ data: Data) throws -> URL {
        let file = root.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
        return file
    }

    // MARK: Header

    @Test func readsTheTypesOfTheTensors() throws {
        func readable(_ data: Data) throws -> Bool? { try GGUFHeader(contentsOf: write("t.gguf", data)).isReadable }
        #expect(try readable(GGUF.qwen(types: [12, 0, 42])) == true)
        #expect(try readable(GGUF.qwen(types: [12, 0, 143])) == false)
        #expect(try readable(GGUF.qwen(types: [142, 0], isRotated: true)) == true)
        #expect(try readable(GGUF.qwen(types: [42, 0], isRotated: true)) == false)
        // A table cut short: no claim, and the rest still counts.
        #expect(try readable(GGUF.qwen(types: [12, 12]).dropLast(20)) == nil)
    }

    @Test func refusesALocalModelOfAnUnknownFormat() async throws {
        try write("me/Tiny/Tiny-PTQ1_0.gguf", GGUF.qwen(types: [143])); try write("me/Good/Good-Q4_K_M.gguf", GGUF.qwen(types: [12]))
        let models = await LocalFinder().models(in: ModelPlace(kind: .folder, folder: root))
        #expect(models.first { $0.repository == "me/Tiny" }?.isSupported == false)
        #expect(models.first { $0.repository == "me/Good" }?.isSupported == true)
    }

    @Test func readsAHeaderInAnyOrder() throws {
        var file = GGUF()
        // Larger than the reader's buffer, before what counts.
        file.texts("tokenizer.ggml.tokens", (0..<150_000).map { "token\($0)" })
        file.ints("tokenizer.ggml.token_type", Array(repeating: 1, count: 400_000))
        file.int("flint.block_count", 48)
        file.ints("flint.attention.head_count_kv", [0, 4, 0, 8, 2])
        file.int("flint.attention.head_count", 32); file.int("flint.embedding_length", 2048)
        file.text("general.name", "  Flint \n"); file.text("general.architecture", "flint"); file.text("general.architecture", "other")
        let header = try GGUFHeader(contentsOf: write("a.gguf", file.data()))
        #expect(header.architecture == "flint" && header.name == "Flint" && header.layers == 48 && header.keyValueHeads == 8)
        #expect(header.shape == ModelShape(attentionLayers: 48, keyValueHeads: 8, headDimension: 64, maximumContext: nil, width: 2048))
    }

    @Test func countsTheLayersOfALoopedModel() throws {
        func file(_ pattern: String, middle: UInt32 = 24) -> Data {
            var file = GGUF()
            file.text("general.architecture", "dory2"); file.text("dory2.layer_pattern", pattern)
            for (key, value): (String, UInt32) in [("block_count", 52), ("embedding_length", 3072), ("attention.head_count", 24), ("attention.head_count_kv", 8), ("attention.key_length", 128),
                                 ("context_length", 262_144), ("input_layer_count", 14), ("recurrent_layer_count", middle)] { file.int("dory2.\(key)", value) }
            return file.data()
        }
        let pattern = String(repeating: "M-M-M*-", count: 5) + "M-M-M-M*-M-M-M-M-"
        let shape = try #require(GGUFHeader(contentsOf: write("d.gguf", file(pattern))).shape)
        // Three of them outside the loop, and three at each of the two usual passes.
        #expect(shape.attentionLayers == 9 && shape.passing(nil) == shape && shape.passing(2) == shape)
        #expect(shape.passing(1).attentionLayers == 6 && shape.passing(4).attentionLayers == 15)
        // As measured on a Mac: 5.3 GB with 65,536 tokens of context. The estimate keeps its usual reserve.
        let fit = MemoryFit.evaluate(weights: 2_693_927_584, shape: shape, context: 65_536, precision: .bf16, limit: 30 << 30)
        #expect(fit.required > 5_600_000_000 && fit.required < 8_000_000_000)
        #expect(try JSONDecoder().decode(ModelShape.self, from: JSONEncoder().encode(shape)) == shape)
        // What makes no sense counts as any other model.
        for broken in [file("M*"), file(pattern, middle: 99), file(pattern, middle: .max)] { #expect(try GGUFHeader(contentsOf: write("d.gguf", broken)).shape?.attentionLayers == 52) }
    }

    @Test func refusesBrokenHeaders() throws {
        func failure(_ data: Data) -> GGUFHeader.Failure? {
            do { _ = try GGUFHeader(contentsOf: write("b.gguf", data)); return nil } catch { return error as? GGUFHeader.Failure }
        }
        let good = GGUF.qwen()
        #expect(failure(Data()) == .notGGUF)
        #expect(failure(Data("GGML1234".utf8)) == .notGGUF)
        #expect(failure(GGUF().data(version: 1)) == .unsupportedVersion(1))
        #expect(failure(GGUF().data()) == .invalid)
        #expect(failure(GGUF().data(count: .max)) == .invalid)
        // Cut at every length: an error each time, never a crash.
        for length in 4..<good.count { #expect(failure(good.prefix(length)) != nil) }
        var huge = GGUF()
        huge.pairs.append(GGUF.string("x") + GGUF.number(UInt32(9)) + GGUF.number(UInt32(10)) + GGUF.number(UInt64.max))
        #expect(failure(huge.data()) == .invalid)
        huge.pairs = [GGUF.string("x") + GGUF.number(UInt32(8)) + GGUF.number(UInt64.max)]
        #expect(failure(huge.data()) == .invalid)
        huge.pairs = []
        huge.text("general.architecture", String(repeating: "a", count: 70_000))
        #expect(failure(huge.data()) == .invalid)
        huge.pairs = [GGUF.string("x") + GGUF.number(UInt32(77))]
        #expect(failure(huge.data()) == .invalid)
    }

    // MARK: Search

    @Test func findsLMStudioModels() async throws {
        try write("unsloth/Qwen3.8-27B-GGUF/Qwen3.8-27B-Q4_K_M.gguf", GGUF.qwen(padding: 100))
        try write("unsloth/Qwen3.8-27B-GGUF/Qwen3.8-27B-Q8_0-00001-of-00002.gguf", GGUF.qwen(padding: 900))
        try write("unsloth/Qwen3.8-27B-GGUF/mmproj-F32.gguf", GGUF.qwen())
        let projector = try write("unsloth/Qwen3.8-27B-GGUF/mmproj-BF16.gguf", GGUF.qwen())
        try write("small/Qwen-4B-GGUF/Qwen-4B-Q4_K_M.gguf", GGUF.qwen(2560))
        try write("mlx-community/Flint-4bit/config.json", Data(#"{"model_type":"flint","hidden_size":2048,"num_hidden_layers":4,"num_attention_heads":8}"#.utf8))
        try write("mlx-community/Flint-4bit/model-00001-of-00002.safetensors", Data(count: 50))
        try write("mlx-community/Flint-4bit/model.safetensors.index.json", Data(#"{"weight_map":{"a":"model-00001-of-00002.safetensors","b":"model-00002-of-00002.safetensors"}}"#.utf8))
        try write("x/y/.hidden.gguf", GGUF.qwen()); try write("x/y/readme.gguf", Data("no".utf8))
        let models = await LocalFinder().models(in: ModelPlace(kind: .lmStudio, folder: root))
        let byName = Dictionary(uniqueKeysWithValues: models.map { ($0.name, $0) })
        let q4 = try #require(byName["unsloth/Qwen3.8-27B-GGUF:Q4_K_M"])
        #expect(q4.isComplete && q4.isSupported == true && q4.projector?.lastPathComponent == projector.lastPathComponent && q4.shape?.attentionLayers == 16)
        #expect(byName["unsloth/Qwen3.8-27B-GGUF:Q8_0"]?.isComplete == false)
        #expect(models.first { $0.name.hasPrefix("small/") }?.isSupported == false)
        let mlx = try #require(byName["mlx-community/Flint-4bit"])
        #expect(mlx.isMLX && !mlx.isComplete && mlx.size == 50 && mlx.isSupported == true)
        #expect(models.first { $0.name.hasPrefix("x/y") }?.isComplete == false)
        #expect(models.count == 5)
    }

    private func ollama(_ path: String, digest: String, media: String = "model") throws {
        try write("manifests/" + path, Data(#"{"layers":[{"mediaType":"application/vnd.ollama.image.\#(media)","digest":"\#(digest)","size":5}]}"#.utf8))
    }

    @Test func findsOllamaModelsAndLinksThem() async throws {
        let digest = String(repeating: "ab", count: 32)
        let blob = try write("blobs/sha256-" + digest, GGUF.qwen(padding: 10))
        try ollama("registry.ollama.ai/library/qwen3.8/27b", digest: "sha256:" + digest)
        try ollama("hf.co/unsloth/Qwen3.8-27B-GGUF/Q4_K_M", digest: "sha256:" + digest)
        try ollama("registry.ollama.ai/library/evil/1", digest: "sha256:../../../etc/passwd")
        try ollama("registry.ollama.ai/library/gone/1", digest: "sha256:" + String(repeating: "0", count: 64))
        try ollama("registry.ollama.ai/library/words/1", digest: "sha256:" + digest, media: "template")
        let models = await LocalFinder().models(in: ModelPlace(kind: .ollama, folder: root))
        #expect(models.map(\.name) == ["ollama/gone:1", "ollama/qwen3.8:27b", "unsloth/Qwen3.8-27B-GGUF:Q4_K_M"])
        #expect(models.map(\.isComplete) == [false, true, true])
        let links = LocalLinks(folder: root.appending(path: "links"))
        for _ in 0..<2 {
            let target = try links.target(of: models[1], textOnly: false)
            #expect(target.model.pathExtension == "gguf" && target.model.resolvingSymlinksInPath().path == blob.path && target.projector == nil)
        }
    }

    @Test func findsTheModelsOfSplash() async throws {
        let blob = try write("hub/blobs/ab/abcd", GGUF.qwen(padding: 30)), file = root.appending(path: "hub/models--me--Big--GGUF/snapshots/1/Big-Q4_K_M.gguf")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: blob)
        let place = try #require(ModelPlace.usual(home: root, environment: ["HF_HUB_CACHE": root.appending(path: "hub").path]).first)
        let model = try #require(await LocalFinder().models(in: place).first)
        #expect(place.kind == .splash && model.repository == "me/Big--GGUF" && model.isComplete)
        // The copy is the file, not the link.
        let copy = try ModelCopy(model, to: root.appending(path: "to"))
        try copy.run { _ in }
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: copy.files[0].target.path)) == nil)
        #expect(try Data(contentsOf: copy.files[0].target) == Data(contentsOf: blob))
    }

    @Test func tellsAMissingDisk() {
        let place = ModelPlace(kind: .ollama, folder: URL(filePath: "/Volumes/No Such Disk/Ollama"))
        #expect(place.missingDisk == "No Such Disk" && !place.exists)
        #expect(ModelPlace(kind: .folder, folder: root.appending(path: "none")).missingDisk == nil)
        #expect(ModelPlace.usual(home: root, environment: ["OLLAMA_MODELS": "/Volumes/No Such Disk/Ollama"]).map(\.kind) == [.ollama])
    }

    @MainActor @Test(.timeLimit(.minutes(1))) func findsTheFolderTheTerminalGivesToOllama() async throws {
        func shell(_ name: String, _ script: String) throws -> URL { try Shell.write("#!/bin/sh\n" + script, as: name, in: root) }
        // Settings may print anything first; the question itself is run as the user's shell would.
        let chatty = try shell("chatty", "echo Welcome; OLLAMA_MODELS='/Volumes/No Such Disk/Ollama'; eval \"$2\"")
        let told = await Shell.value(of: "OLLAMA_MODELS", shell: chatty)
        #expect(told == "/Volumes/No Such Disk/Ollama")
        #expect(ModelPlace.usual(ollama: told, home: root, environment: [:]).map(\.missingDisk) == ["No Such Disk"])
        let silent = await Shell.value(of: "KANONOTAN_NOT_SET", shell: try shell("silent", "eval \"$2\"")), none = await Shell.value(of: "A", shell: root.appending(path: "none"))
        #expect(silent == nil && none == nil)
        let start = ContinuousClock.now
        let stuck = await Shell.value(of: "A", shell: try shell("stuck", "exec sleep 30"), wait: .milliseconds(300))
        #expect(stuck == nil && ContinuousClock.now - start < .seconds(10))

        let library = LocalLibrary(file: root.appending(path: "memory.json"), usual: { ModelPlace.usual(ollama: $0, home: .temporaryDirectory.appending(path: "none"), environment: [:]) }, ollama: { told })
        await library.refresh()
        #expect(library.places.map(\.kind) == [.ollama])
    }

    /// Nobody holds the program any more, only its lines.
    @MainActor @Test(.timeLimit(.minutes(1))) func readsAProgramToItsEnd() async throws {
        // The queues are busy: the end of the program may be told before the end of its words.
        let isOver = Mutex(false)
        defer { isOver.withLock { $0 = true } }
        for _ in 0..<(2 * ProcessInfo.processInfo.activeProcessorCount) {
            DispatchQueue.global().async { while !isOver.withLock({ $0 }) { usleep(200); for _ in 0..<20_000 { _ = getpid() } } }
        }
        for _ in 0..<200 {
            var last = ""
            for await line in try Program(SplashCommand(program: URL(filePath: "/bin/echo"), arguments: ["-n", "last"], environment: [:], directory: root)).lines { last = line }
            #expect(last == "last")
        }
    }

    @MainActor @Test(.timeLimit(.minutes(1))) func readsAProgramWhileAnotherIsSilent() async throws {
        func run(_ script: String) throws -> Program {
            try Program(SplashCommand(program: URL(filePath: "/bin/sh"), arguments: ["-c", script], environment: [:], directory: root))
        }
        let silent = try run("exec sleep 8")
        try await Task.sleep(for: .milliseconds(200))
        let start = ContinuousClock.now
        var lines: [String] = []
        for await line in try run(#"printf 'one\r50 %%\r\n\nété\nlast'"#).lines { lines.append(line) }
        #expect(lines == ["one", "50 %", "été", "last"])
        #expect(ContinuousClock.now - start < .seconds(5))
        silent.kill()
    }

    @Test func knowsAFolderWithOrWithoutAFinalSlash() throws {
        let one = ModelPlace(kind: .folder, folder: root), other = try JSONDecoder().decode(ModelPlace.self, from: Data(#"{"kind":"folder","folder":"file://\#(root.path)/"}"#.utf8))
        #expect(one == other && Set([one, other]).count == 1)
    }

    @Test func makesNamesSplashTakes() {
        #expect(LocalFinder.word("a b é/../c", limit: 64) == "a-b-c" || LocalFinder.word("a b é/../c", limit: 64).wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]*/) != nil)
        #expect(LocalFinder.word("...", limit: 9) == "model" && LocalFinder.word("Q4_K_M", limit: 64) == "Q4_K_M")
    }

    @Test func keepsModelsOfOneFolderApart() async throws {
        for name in ["One-27B-Q4_K_M.gguf", "Two-27B-Q4_K_M.gguf", "Three-Q8_0-00001-of-00002.GGUF", "Three-Q8_0-00002-of-00002.GGUF"] { try write("mine/" + name, GGUF.qwen()) }
        let models = await LocalFinder().models(in: ModelPlace(kind: .folder, folder: root.appending(path: "mine")))
        #expect(models.map(\.files.count).sorted() == [1, 1, 2] && models.allSatisfy(\.isComplete))
    }

    // MARK: Copy

    private func model(_ kind: ModelPlace.Kind = .lmStudio) async throws -> LocalModel {
        try write("from/me/Big-GGUF/Big-Q4_K_M.gguf", GGUF.qwen(padding: 20_000_000))
        return try #require(await LocalFinder().models(in: ModelPlace(kind: kind, folder: root.appending(path: "from"))).first)
    }

    @Test func copiesWithoutTakingSpace() async throws {
        let model = try await model(), to = root.appending(path: "to")
        try ModelCopy(model, to: to).run { _ in }
        let copy = try #require(await LocalFinder().models(in: ModelPlace(kind: .folder, folder: to)).first)
        #expect(copy.name == model.name && copy.size == model.size)
        #expect(FileManager.default.contentsEqual(atPath: copy.id, andPath: model.id))
        // Again: the same file is recognised.
        try ModelCopy(model, to: to).run { _ in }
    }

    @Test func goesOnFromAStoppedCopyAndChecksIt() async throws {
        let model = try await model(), to = root.appending(path: "to"), copy = try ModelCopy(model, to: to)
        let partial = "to/me/Big-GGUF/.Big-Q4_K_M.gguf.kanonotan-partial", original = try Data(contentsOf: URL(filePath: model.id))
        try write(partial, original.prefix(9_000_001))
        try copy.run { _ in }
        #expect(try Data(contentsOf: copy.files[0].target) == original)
        // A wrong start is found by the check, and nothing gets the name.
        try FileManager.default.removeItem(at: copy.files[0].target)
        try write(partial, Data(repeating: 1, count: 5_000_000))
        #expect(throws: ModelCopy.Failure.damaged("Big-Q4_K_M.gguf")) { try copy.run { _ in } }
        #expect(!FileManager.default.fileExists(atPath: copy.files[0].target.path))
        #expect(throws: ModelCopy.Failure.damaged("Big-Q4_K_M.gguf")) { try copy.removeOriginals() }
        #expect(FileManager.default.fileExists(atPath: model.id))
    }

    @Test func neverReplacesAnotherFile() async throws {
        let model = try await model(), other = Data(count: 12)
        let taken = try write("to/me/Big-GGUF/Big-Q4_K_M.gguf", other)
        #expect(throws: ModelCopy.Failure.taken("Big-Q4_K_M.gguf")) { try ModelCopy(model, to: self.root.appending(path: "to")).run { _ in } }
        #expect(try Data(contentsOf: taken) == other)
        #expect(throws: ModelCopy.Failure.sameFolder) { try ModelCopy(model, to: self.root.appending(path: "from")) }
    }

    @Test func leavesWhatItDidNotCopy() async throws {
        try write("from/me/Flint/config.json", Data(#"{"model_type":"flint"}"#.utf8))
        try write("from/me/Flint/model.safetensors", Data(count: 9))
        let from = ModelPlace(kind: .lmStudio, folder: root.appending(path: "from"))
        let model = try #require(await LocalFinder().models(in: from).first)
        #expect(try ModelCopy(model, to: root.appending(path: "to")).originals.map(\.lastPathComponent) == ["Flint"])
        try write("from/me/Flint/notes/mine.txt", Data(count: 1))
        #expect(try ModelCopy(model, to: root.appending(path: "to")).originals.allSatisfy { !$0.hasDirectoryPath && $0.lastPathComponent != "Flint" })
    }

    @Test func servesAFileWhereItIs() throws {
        let prefix = root.appending(path: "brew")
        for file in ["bin/splash", "opt/splash/libexec/python/bin/python3", "opt/splash/libexec/install/models.py"] {
            let url = try write("brew/" + file, Data()); try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        let runtime = try #require(SplashRuntime(prefix: prefix)), file = URL(filePath: "/m/a b.gguf"), projector = URL(filePath: "/m/p.gguf")
        var settings = ServeSettings()
        #expect(runtime.serve("a/b", files: (file, projector), port: 8000, settings: settings, owner: 1).arguments.suffix(4) == ["--model-dir", "/m/a b.gguf", "--mmproj", "/m/p.gguf"])
        settings.textOnly = true
        #expect(!runtime.serve("a/b", files: (file, projector), port: 8000, settings: settings, owner: 1).arguments.contains("--mmproj"))
        let draft = runtime.fetchDraft("o/d", token: "hf_x")
        #expect(draft.arguments.suffix(5) == ["component", "--kind", "draft", "--repo", "o/d"] && draft.environment["HF_TOKEN"] == "hf_x")
    }

    // MARK: Library

    @MainActor private func library(_ folder: String = "from") -> LocalLibrary {
        let place = ModelPlace(kind: .lmStudio, folder: root.appending(path: folder))
        return LocalLibrary(file: root.appending(path: "memory.json"), usual: { _ in [place] }, ollama: { nil }, trash: { try FileManager.default.removeItem(at: $0) })
    }

    @MainActor private func finish(_ library: LocalLibrary) async throws {
        while library.copy != nil { try await Task.sleep(for: .milliseconds(20)) }
    }

    @MainActor @Test(.timeLimit(.minutes(1))) func movesToTheTrashOnlyAfterTheCopy() async throws {
        _ = try await model()
        let library = library()
        await library.setDestination(root.appending(path: "to"))
        let model = try #require(library.models.first)
        var name: String?
        library.start(model, isMove: true) { name = $0.name }
        try await finish(library)
        #expect(library.failures.isEmpty)
        #expect(name == model.name)
        #expect(!FileManager.default.fileExists(atPath: model.id))
        #expect(library.models.map(\.place.kind) == [.folder])
    }

    @MainActor @Test func deletesOnlyTheFilesOfAModel() async throws {
        for name in ["Big-Q4_K_M.gguf", "Big-Q8_0.gguf", "mmproj-BF16.gguf"] { try write("from/me/Big-GGUF/" + name, GGUF.qwen()) }
        let library = library()
        await library.refresh()
        func left() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "from/me/Big-GGUF").path).sorted() }
        await library.delete(try #require(library.models.first { $0.variant == "Q4_K_M" }))
        #expect(try left() == ["Big-Q8_0.gguf", "mmproj-BF16.gguf"] && library.models.count == 1)
        // The last one takes the projector along.
        await library.delete(try #require(library.models.first))
        #expect(try left().isEmpty && library.models.isEmpty && library.failures.isEmpty)
    }

    @Test func tellsWhyAModelDoesNotRun() async throws {
        try write("me/Tiny/Tiny-PTQ1_0.gguf", GGUF.qwen(types: [143])); try write("me/Odd/Odd-Q4_K_M.gguf", GGUF.qwen(types: [143]))
        try write("me/Small/Small-Q4_K_M.gguf", GGUF.qwen(2560, types: [12])); try write("me/Good/Good-Q4_K_M.gguf", GGUF.qwen(types: [12]))
        for (name, text) in ["Old": #"{"model_type":"llama"}"#, "Fast": #"{"model_type":"qwen3","architectures":["DFlash2DraftModel"]}"#, "Own": #"{"model_type":"nemochonk","hidden_size":3072}"#, "Usual": #"{"model_type":"mistral_large5","text_config":{"hidden_size":3072}}"#] {
            try write("me/\(name)/config.json", Data(text.utf8)); try write("me/\(name)/model.safetensors", Data(count: 9))
        }
        let models = await LocalFinder().models(in: ModelPlace(kind: .lmStudio, folder: root))
        func obstacle(_ name: String) -> EngineSupport.Obstacle? { models.first { $0.repository == "me/" + name }?.obstacle }
        #expect(models.count == 8 && obstacle("Good") == nil)
        // Arranged for another program, under the name of the GGUF ones.
        #expect(obstacle("Own") == .layout && obstacle("Usual") == nil)
        #expect(obstacle("Tiny") == .format("PTQ1_0") && obstacle("Odd") == .weights)
        #expect(obstacle("Small") == .size(architecture: "qwen35", width: 2560, known: [5120]))
        #expect(obstacle("Old") == .architecture("llama") && obstacle("Fast") == .speedUp)
        #expect(EngineSupport.obstacle(variant: "Q2_0", isRotated: true) == .rotated && EngineSupport.obstacle(variant: "Q2_0") == nil)
        #expect(models.first?.page?.absoluteString.hasPrefix("https://huggingface.co/me/") == true)
    }

    @MainActor private final class Holder { var library: LocalLibrary? }

    /// The copy is then the only one left: it must not count as cancelled.
    @MainActor @Test(.timeLimit(.minutes(1))) func finishesAMoveCancelledTooLate() async throws {
        _ = try await model()
        let place = ModelPlace(kind: .lmStudio, folder: root.appending(path: "from")), holder = Holder()
        let library = LocalLibrary(file: root.appending(path: "memory.json"), usual: { _ in [place] }, ollama: { nil }, trash: { file in
            DispatchQueue.main.sync { MainActor.assumeIsolated { holder.library?.cancel() } }
            try FileManager.default.removeItem(at: file)
        })
        holder.library = library
        await library.setDestination(root.appending(path: "to"))
        var name: String?
        library.start(try #require(library.models.first), isMove: true) { name = $0.name }
        try await finish(library)
        #expect(name != nil && library.failures.isEmpty)
    }

    @MainActor @Test func remembersTheModelsOfADiskThatIsAway() async throws {
        _ = try await model()
        let first = library()
        await first.refresh()
        try FileManager.default.moveItem(at: root.appending(path: "from"), to: root.appending(path: "away"))
        let second = library()
        await second.refresh()
        let model = try #require(second.models.first)
        #expect(second.isAway(model) && second.models == first.models)
    }

    @MainActor @Test func neverMovesFromOllama() async throws {
        let digest = String(repeating: "cd", count: 32), blob = try write("ollama/blobs/sha256-" + digest, GGUF.qwen(padding: 10))
        try write("ollama/manifests/registry.ollama.ai/library/qwen3.8/27b", Data(#"{"layers":[{"mediaType":"application/vnd.ollama.image.model","digest":"sha256:\#(digest)","size":5}]}"#.utf8))
        let library = library("none")
        await library.add(root.appending(path: "ollama"))
        await library.setDestination(root.appending(path: "to"))
        let model = try #require(library.models.first)
        #expect(model.place.kind == .ollama)
        var name: String?
        library.start(model, isMove: true) { name = $0.name }
        try await finish(library)
        #expect(FileManager.default.fileExists(atPath: blob.path) && library.models.count == 2)
        #expect(name == "ollama/qwen3.8")
        #expect(library.twins(of: model).count == 1)
    }
}
