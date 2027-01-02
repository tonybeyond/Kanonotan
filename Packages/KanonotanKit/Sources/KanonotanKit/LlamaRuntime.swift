import Darwin
import Foundation

/// What runs a model.
public enum Engine: String, Codable, Hashable, Sendable, CaseIterable {
    case splash, llama

    public var title: String { switch self { case .splash: "Splash"; case .llama: "llama.cpp" } }
}

/// The llama.cpp that Homebrew installed, for the GGUF models Splash does not run, or one made for a single architecture. It is only run, never changed.
public struct LlamaRuntime: Hashable, Sendable {
    public static let installCommand = "brew install llama.cpp"
    /// The one Kanonotan was tried with.
    public static let tried = "1.2.0"

    public let program: URL
    private let root: URL
    /// Nil for the official one.
    public let recipe: LlamaRecipe?

    public static func find(in prefixes: [String] = SplashRuntime.prefixes) -> LlamaRuntime? {
        prefixes.lazy.compactMap { LlamaRuntime(prefix: URL(filePath: $0)) }.first
    }

    init?(prefix: URL) {
        program = prefix.appending(path: "bin/llama-server")
        root = prefix.appending(path: "opt/llama.cpp")
        recipe = nil
        guard FileManager.default.isExecutableFile(atPath: program.path) else { return nil }
    }

    init?(recipe: LlamaRecipe, program: URL) {
        (self.program, root, self.recipe) = (program, program.deletingLastPathComponent(), recipe)
        guard FileManager.default.isExecutableFile(atPath: program.path) else { return nil }
    }

    /// Homebrew links `opt/llama.cpp` to a folder named after the version.
    public var version: String? {
        if let recipe { return String(recipe.revision.prefix(10)) }
        let name = root.resolvingSymlinksInPath().lastPathComponent
        return name.first?.isNumber == true ? name : nil
    }

    /// Writes a script for the user's terminal, as for Splash.
    public static func writeInstaller(in directory: URL, homebrew: URL) throws -> URL {
        try Shell.write("#!/bin/sh\nexec \(Shell.quoted(homebrew.path)) install llama.cpp\n", as: "llama.cpp.command", in: directory)
    }

    public static func writeUpdater(in directory: URL, homebrew: URL) throws -> URL {
        let brew = Shell.quoted(homebrew.path)
        return try Shell.write("#!/bin/sh\n\(brew) update && exec \(brew) upgrade llama.cpp\n", as: "llama.cpp update.command", in: directory)
    }

    /// llama.cpp does not end with the app that started it: a second shell watches `owner`, and ends with the server.
    /// The first becomes the server, which so keeps its process number.
    private static let watch = """
    owner=$1; shift
    (while kill -0 $$; do
      if ! kill -0 "$owner"; then
        kill $$
        for i in 1 2 3 4 5 6 7 8 9 10; do sleep 1; kill -0 $$ || exit; done
        kill -9 $$; exit
      fi
      sleep 2
    done) 2>/dev/null &
    exec "$@"
    """

    public func serve(files: (model: URL, projector: URL?), parts: [URL] = [], maximumContext: Int?, port: Int, settings: ServeSettings, owner: Int32) -> SplashCommand {
        var arguments = ["--model", files.model.path] + settings.llamaArguments(maximumContext: maximumContext, port: port)
        if let projector = files.projector, !settings.textOnly { arguments += ["--mmproj", projector.path] }
        var start = [program.path]
        if let recipe {
            arguments += recipe.arguments(settings)
            start = Self.closed(program, [files.model] + parts + (files.projector.map { [$0] } ?? [])) + start
        }
        // The user's own settings of llama.cpp would mix with those of the app.
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("LLAMA_") }
        environment["HF_TOKEN"] = nil
        return SplashCommand(program: URL(filePath: "/bin/sh"), arguments: ["-c", Self.watch, "sh", String(owner)] + start + arguments,
                             environment: environment, directory: .temporaryDirectory)
    }

    /// Why it did not start, from its log.
    static func failure(in log: String) -> String {
        let errors = log.split(separator: "\n").compactMap { line in line.firstMatch(of: /^[\d.]+ E +(.+)$/).map { String($0.1) } }
        if let reason = errors.lazy.compactMap({ $0.firstMatch(of: /error loading model: (.+)/) }).first { return "error: " + reason.1 }
        return (errors.last ?? log.split(separator: "\n").last.map(String.init)).map { "error: " + $0 } ?? ""
    }
}

extension ServeSettings {
    /// What the user leaves open: as much as agents need, where the model can.
    public static let usualContext = 65_536

    /// When the memory is freed, without requests. Nil for never; 10 minutes unless told otherwise, as Splash does.
    var llamaPauseMinutes: Int? {
        let minutes = problems.contains(.idleRelease) ? 10 : idleReleaseMinutes ?? 10
        return minutes > 0 ? minutes : nil
    }

    func llamaArguments(maximumContext: Int?, port: Int) -> [String] {
        // No page of its own, no download, and no answer to the pages of the web.
        var args = ["--alias", Self.clientName, "--host", "127.0.0.1", "--port", String(port), "--no-ui", "--offline", "--metrics", "--cors-origins", "localhost"]
        let invalid = problems
        func add(_ name: String, _ problem: Problem, _ value: String?) { if let value, !invalid.contains(problem) { args += [name, value] } }
        let context = context.flatMap { invalid.contains(.context) ? nil : $0 } ?? Self.usualContext
        args += ["--ctx-size", String(min(context, maximumContext ?? .max))]
        // Older conversations, which it keeps even at rest. Left to itself, it takes up to 8 GB; the memory estimate has 2 for the rest.
        args += ["--cache-ram", "2048"]
        if let concurrentRequests, !invalid.contains(.concurrentRequests) {
            // Else each request would only get its part of the context.
            args += ["--parallel", String(concurrentRequests), "--kv-unified"]
        }
        if cachePrecision == "int8" { args += ["--cache-type-k", "q8_0", "--cache-type-v", "q8_0"] }
        if wholeInMemory == true { args += ["--load-mode", "mmap+mlock"] }
        if let pause = llamaPauseMinutes { args += ["--sleep-idle-seconds", String(pause * 60)] }
        add("--temp", .temperature, temperature.map { String($0) })
        add("--top-p", .topP, topP.map { String($0) })
        add("--top-k", .topK, topK.map { String($0) })
        add("--min-p", .minP, minP.map { String($0) })
        if reasoningEffort == "none" { args += ["--reasoning", "off"] } else { add("--reasoning-effort", .reasoningEffort, reasoningEffort) }
        add("--reasoning-budget", .thinkingBudget, thinkingBudget.map { String($0) })
        return args
    }
}

extension ServerStatus {
    /// From what llama.cpp tells in three places. Nil without its figures.
    init?(metrics: Data, slots: Data?, completed: Int, memory: Int64?) {
        var values: [Substring: Double] = [:]
        for line in String(decoding: metrics, as: UTF8.self).split(separator: "\n") where line.hasPrefix("llamacpp:") {
            let parts = line.dropFirst(9).split(separator: " ")
            if parts.count == 2, let value = Double(parts[1]), value.isFinite { values[parts[0]] = value }
        }
        guard let read = values["prompt_tokens_total"] else { return nil }
        func count(_ name: Substring) -> Int64 { Int64(exactly: (values[name] ?? 0).rounded()) ?? 0 }
        func speed(_ tokens: Substring, _ seconds: Substring) -> Double? {
            guard let time = values[seconds], time > 0, let all = values[tokens], all > 0 else { return nil }
            return all / time
        }
        let all = slots.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] } ?? []
        let busy = all.filter { $0["is_processing"] as? Bool == true }
        let proposed = count("spec_decode_num_draft_tokens_total"), cached = count("prompt_tokens_cached_total")
        self.init(contextTokens: all.first?["n_ctx"] as? Int, memoryBytes: memory,
                  tokensPerSecond: speed("tokens_predicted_total", "tokens_predicted_seconds_total"),
                  readingTokensPerSecond: speed("prompt_tokens_total", "prompt_seconds_total"),
                  tokensRead: Int64(read), tokensWritten: count("tokens_predicted_total"),
                  keptProposals: proposed > 0 ? Double(count("spec_decode_num_accepted_tokens_total")) / Double(proposed) : nil,
                  promptTokens: Int64(read) + cached, cachedTokens: cached,
                  requests: busy.compactMap { slot in
                      guard let id = slot["id_task"] as? Int64 else { return nil }
                      func count(_ name: String) -> Int64 { max(slot[name] as? Int64 ?? 0, 0) }
                      let written = (slot["next_token"] as? [[String: Any]])?.first?["n_decoded"] as? Int64 ?? 0
                      let read = count("n_prompt_tokens_processed") + count("n_prompt_tokens_cache")
                      // The prompt grows by what is being read, then by what is written.
                      return LiveRequest(id: id, phase: written > 0 ? .writing : .reading, prompt: max(count("n_prompt_tokens") - written, read), read: read, written: written, age: 0)
                  }, completedRequests: completed, isReleased: false)
    }

    /// With the figures it had after its last request.
    func resting(isAsleep: Bool, memory: Int64?) -> ServerStatus {
        ServerStatus(contextTokens: contextTokens, memoryBytes: memory, tokensPerSecond: tokensPerSecond, readingTokensPerSecond: readingTokensPerSecond, tokensRead: tokensRead,
                     tokensWritten: tokensWritten, keptProposals: keptProposals, promptTokens: promptTokens, cachedTokens: cachedTokens, requests: [], completedRequests: completedRequests, isReleased: isAsleep)
    }

    /// What a program holds, the files it reads as memory included: that is where llama.cpp has the model.
    static func memory(of pid: Int32) -> Int64? {
        var info = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) } }
        return result == 0 ? Int64(clamping: info.ri_resident_size) : nil
    }
}

/// What llama.cpp tells of itself and of its model.
struct LlamaProperties {
    let isAsleep: Bool
    let reasoning: Reasoning?

    init?(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        isAsleep = object["is_sleeping"] as? Bool ?? false
        let can = object["chat_template_caps"] as? [String: Any]
        let efforts = can?["supports_reasoning_effort"] as? Bool == true ? can?["reasoning_effort_levels"] as? [String] ?? [] : []
        reasoning = (object["chat_template"] as? String).map { Reasoning(efforts: Reasoning.all.filter(efforts.contains), canTurnOff: $0.contains("enable_thinking")) }
    }
}
