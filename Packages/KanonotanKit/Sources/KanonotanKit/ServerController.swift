import Foundation
import Observation

/// How much of the latest prompts was read before, and so did not have to be read again.
public struct CacheUse: Hashable, Sendable {
    public let cached: Int64
    public let total: Int64
    public var share: Double { Double(cached) / Double(total) }

    /// Nil without a new prompt between the two.
    init?(from old: ServerStatus?, to new: ServerStatus) {
        // An engine that restarted counts from zero again.
        let old = old.flatMap { $0.promptTokens <= new.promptTokens && $0.cachedTokens <= new.cachedTokens ? $0 : nil }
        (cached, total) = (new.cachedTokens - (old?.cachedTokens ?? 0), new.promptTokens - (old?.promptTokens ?? 0))
        if total <= 0 || cached > total { return nil }
    }
}

/// Starts, follows and stops one Splash server.
@MainActor @Observable public final class ServerController {
    public enum State: Hashable, Sendable {
        case stopped
        /// With the share of the warm-up done, once it runs.
        case starting(Double?)
        case ready
        case recovering
        case stopping
        case failed(String)
    }

    public private(set) var state = State.stopped
    /// The model served, or the last one that was.
    public private(set) var model: String?
    /// That model, when it is another app's or in a folder of the user's.
    public private(set) var local: LocalModel?
    public private(set) var port = 8000
    public private(set) var status: ServerStatus? {
        didSet { if let status, let new = CacheUse(from: oldValue, to: status) { lastCacheUse = new } }
    }
    /// For the latest request, or the few that came together.
    public private(set) var lastCacheUse: CacheUse?
    /// The latest mistake in the settings of an app that uses the server.
    public private(set) var clientMistake: ClientMistake?
    /// Called with what a running model shows of itself.
    @ObservationIgnored public var learned: (String, ModelFacts) -> Void = { _, _ in }
    public let log: URL
    private let records: URL
    private let links: LocalLinks
    public enum Testing: Hashable, Sendable {
        case speed
        case tools(done: Int)
        /// A comparison asks, and shows it on its own page.
        case comparison
    }

    public static let toolQuestions = ToolTest.questions.count
    /// The test that runs, and why the last one failed.
    public private(set) var testing: Testing?
    public private(set) var testFailure: String?
    @ObservationIgnored private var test: Task<Void, Never>?
    private var program: Program?
    @ObservationIgnored private var retry: (() -> Void)?
    private var settings = ServeSettings()
    private var facts = ModelFacts()
    /// The short questions of the tool test say little of the speed an agent gets, and the status counts them too.
    private var countsTools = false

    /// `records` is where Splash keeps the state of each server, whatever its settings.
    public init(log: URL, records: URL = .applicationSupportDirectory.appending(path: "Splash/runtime"),
                links: URL = .applicationSupportDirectory.appending(path: "Kanonotan/links")) {
        self.links = LocalLinks(folder: links)
        self.log = log
        self.records = records
    }

    public var isRunning: Bool { program != nil }
    public var address: String { "http://127.0.0.1:\(port)" }

    /// The repository of the speed-up model chosen in the settings, when it is not on this Mac.
    private var absentSpeedUp: String?

    /// The draft to download when a model cannot start for want of it.
    public var missingDraft: String? {
        guard case .failed(let reason) = state else { return nil }
        if let absentSpeedUp { return absentSpeedUp }
        guard local != nil else { return nil }
        return reason.firstMatch(of: /run 'hf download ([\w.-]+\/[\w.-]+)'/).map { String($0.1) }
    }

    /// `hasRoom` tells whether this Mac should hold the whole model, for settings that leave it open.
    public func start(_ model: String, port: Int, settings: ServeSettings, hasRoom: Bool = false, runtime: SplashRuntime) {
        start(model, local: nil, port: port, settings: settings, hasRoom: hasRoom, runtime: runtime)
    }

    public func start(_ model: LocalModel, port: Int, settings: ServeSettings, hasRoom: Bool = false, runtime: SplashRuntime) {
        start(model.name, local: model, port: port, settings: settings, hasRoom: hasRoom, runtime: runtime)
    }

    private func start(_ model: String, local: LocalModel?, port: Int, settings: ServeSettings, hasRoom: Bool, runtime: SplashRuntime) {
        guard program == nil else { return }
        retry = nil
        var settings = settings
        if settings.wholeInMemory == nil, hasRoom {
            // Other apps may hold that room: then Splash decides what stays on the SSD, as it does by itself.
            retry = { [self, settings] in start(model, local: local, port: port, settings: settings, hasRoom: false, runtime: runtime) }
            settings.wholeInMemory = true
        }
        (self.model, self.local, self.port, status, state) = (model, local, port, nil, .starting(nil))
        (self.settings, facts, testFailure, countsTools) = (settings, ModelFacts(), nil, false)
        (lastCacheUse, clientMistake) = (nil, nil)
        absentSpeedUp = nil
        var speedUp: URL?
        if let chosen = settings.speedUpModel.flatMap(SpeedUpModel.init) {
            speedUp = chosen.files
            if speedUp == nil {
                if case .repository(let name) = chosen { absentSpeedUp = name }
                state = .failed("error: the speed-up model \(settings.speedUpModel ?? "") is not on this Mac")
                return
            }
        }
        do {
            let files = try local.map { try links.target(of: $0, textOnly: settings.textOnly) }
            try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: log)
            let output = try FileHandle(forWritingTo: log)
            defer { try? output.close() }
            let command = runtime.serve(model, files: files, speedUp: speedUp, port: port, settings: settings, owner: ProcessInfo.processInfo.processIdentifier)
            let program = try Program(command, log: output)
            self.program = program
            let following = Task { await follow(program.pid) }
            Task {
                _ = await program.exit.value
                following.cancel()
                ended(program.pid)
            }
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// Splash lets running requests finish for a few seconds, and asks for 30 s before it is killed.
    public func stop() async {
        guard let program else { return }
        state = .stopping
        program.stop()
        let overdue = Task {
            try await Task.sleep(for: .seconds(30))
            program.kill()
        }
        _ = await program.exit.value
        overdue.cancel()
    }

    /// Has the model read and write enough for its speeds to be learned from the status.
    public func testSpeed() {
        run(.speed) { [self] model in
            let before = await fetch("/status").flatMap(ServerStatus.init)
            _ = try await answer(to: Self.speedTest(model: model))
            guard let after = await fetch("/status").flatMap(ServerStatus.init), !Task.isCancelled else { return }
            status = after
            if countsTools, let before {
                facts.reading = Self.speed(from: (before.tokensRead, before.readingTokensPerSecond), to: (after.tokensRead, after.readingTokensPerSecond)) ?? facts.reading
                facts.writing = Self.speed(from: (before.tokensWritten, before.tokensPerSecond), to: (after.tokensWritten, after.tokensPerSecond)) ?? facts.writing
                learned(model, facts)
            } else {
                await learn(from: after)
            }
        }
    }

    /// Asks for what only a tool can tell, and counts the right calls.
    public func testTools() {
        run(.tools(done: 0)) { [self] model in
            _ = try await toolScore(of: model) { testing = .tools(done: $0) }
        }
    }

    private func toolScore(of model: String, progress: (Int) -> Void) async throws -> ToolScore {
        countsTools = true
        var score = ToolScore(total: ToolTest.questions.count)
        for (index, question) in ToolTest.questions.enumerated() {
            let data = try await answer(to: ToolTest.request(question, model: model))
            switch ToolTest.outcome(of: data, to: question) {
            case .right: score.right += 1
            case .withoutTool: score.withoutTool += 1
            case .wrong: break
            case nil: throw TestFailure(message: Self.message(in: data))
            }
            // The server may have changed hands during the wait.
            guard self.model == model, !Task.isCancelled else { throw CancellationError() }
            progress(index + 1)
        }
        facts.tools = score
        learned(model, facts)
        return score
    }

    /// The tool test, for a comparison.
    func scoreTools(progress: (Int) -> Void) async throws -> ToolScore {
        guard state == .ready, testing == nil, let model else { throw CancellationError() }
        testing = .comparison
        defer { testing = nil }
        return try await toolScore(of: model, progress: progress)
    }

    /// Asks one question, for a comparison.
    func ask(_ question: String) async throws -> ModelAnswer {
        guard state == .ready, testing == nil, let model else { throw CancellationError() }
        testing = .comparison
        defer { testing = nil }
        let data = try await answer(to: ModelAnswer.request(question, model: model))
        guard let answer = ModelAnswer(data) else { throw TestFailure(message: Self.message(in: data)) }
        return answer
    }

    struct TestFailure: Error { let message: String }

    static func words(_ error: any Error) -> String { (error as? TestFailure)?.message ?? error.localizedDescription }

    private func run(_ kind: Testing, _ body: @escaping (String) async throws -> Void) {
        guard state == .ready, testing == nil, let model else { return }
        (testing, testFailure) = (kind, nil)
        test = Task {
            defer { testing = nil }
            do { try await body(model) } catch {
                // Cancelled, or the server stopped, which its own state tells.
                if !Task.isCancelled, state == .ready { testFailure = Self.words(error) }
            }
        }
    }

    private func answer(to body: Data) async throws -> Data {
        guard let url = URL(string: address + "/v1/chat/completions") else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: 900)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (data, response) = try await Self.session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw TestFailure(message: Self.message(in: data)) }
        return data
    }

    public func cancelTest() { test?.cancel() }

    /// About 2,800 tokens to read and 256 to write: a minute at most on a slow model.
    static func speedTest(model: String) throws -> Data {
        let text = (0..<150).map { "Item \($0): the value of sensor \($0 * 7 % 113) is \($0 * $0 % 977)." }.joined(separator: " ")
        return try JSONSerialization.data(withJSONObject: [
            "model": model, "max_tokens": 256, "ignore_eos": true,
            // Else a second test would find the first one's prompt in the cache.
            "cache_salt": UUID().uuidString,
            "messages": [["role": "user", "content": text + "\nWrite a Swift type that stores these values and computes their mean, median and variance, with tests."]],
        ] as [String: Any])
    }

    /// The speed between two readings of a total and of its average speed.
    static func speed(from old: (tokens: Int64, speed: Double?), to new: (tokens: Int64, speed: Double?)) -> Double? {
        guard let speed = new.speed, speed > 0 else { return nil }
        let seconds = Double(new.tokens) / speed - (old.speed.map { Double(old.tokens) / $0 } ?? 0)
        return new.tokens > old.tokens && seconds > 0 ? Double(new.tokens - old.tokens) / seconds : nil
    }

    static func message(in answer: Data) -> String {
        let error = (try? JSONSerialization.jsonObject(with: answer) as? [String: Any])?["error"]
        return (error as? [String: Any])?["message"] as? String ?? error as? String ?? String(decoding: answer.prefix(200), as: UTF8.self)
    }

    private func ended(_ pid: Int32) {
        // A failure is recorded under the server's own pid; a refusal before that only in the log.
        state = state == .stopping ? .stopped : .failed(record(of: pid)?.failure ?? Self.lastError(in: log))
        (program, status) = (nil, nil)
        cancelTest()
        if case .failed(let reason) = state, reason.localizedCaseInsensitiveContains("memory"), let retry { retry() }
    }

    public func forgetClientMistake() { clientMistake = nil }

    private func follow(_ pid: Int32) async {
        var lines = NewLines(of: log)
        while !Task.isCancelled {
            if let record = record(of: pid), state != .stopping {
                switch record.phase {
                case .starting, .loading: state = .starting(nil)
                case .warming: state = .starting(record.progress)
                case .ready: (state, retry) = (.ready, nil)
                case .recovering: state = .recovering
                case .failed, nil: break
                }
            }
            if state == .ready, let latest = await fetch("/status").flatMap(ServerStatus.init), !Task.isCancelled {
                status = latest
                await learn(from: latest)
            }
            if state == .ready, let mistake = lines.read().compactMap({ ClientMistake(line: $0) }).last { clientMistake = mistake }
            try? await Task.sleep(for: state == .ready ? .seconds(2) : .milliseconds(400))
        }
    }

    private func record(of pid: Int32) -> ServeRecord? {
        guard let data = try? Data(contentsOf: records.appending(path: "serve-\(port).json")),
              let record = ServeRecord(data), record.pid == pid else { return nil }
        return record
    }

    private func learn(from status: ServerStatus) async {
        guard let model else { return }
        var reasoning: Reasoning?
        // With an effort for every request, Splash no longer tells what the model knows.
        if facts.reasoning == nil, !(settings.effortForAll && settings.reasoningEffort != nil), let data = await fetch("/v1/models") {
            reasoning = Reasoning(models: data)
            // Then it is the effort of the settings, not the model's.
            if settings.reasoningEffort != nil { reasoning?.usual = nil }
        }
        guard self.model == model, !Task.isCancelled else { return }
        // Read only now: a test may have ended during the wait.
        var new = facts
        new.reasoning = new.reasoning ?? reasoning
        // Too few tokens tell little of the speed.
        if !countsTools, status.tokensRead >= 2000 { new.reading = status.readingTokensPerSecond }
        if !countsTools, status.tokensWritten >= 200 { new.writing = status.tokensPerSecond }
        guard new != facts else { return }
        facts = new
        learned(model, new)
    }

    private func fetch(_ path: String) async -> Data? {
        guard let url = URL(string: address + path) else { return nil }
        return try? await Self.session.data(for: URLRequest(url: url, timeoutInterval: 3)).0
    }

    /// No proxy: the server is on this Mac.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration)
    }()

    static func lastError(in log: URL) -> String {
        let lines = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n")
        return String(lines.last { $0.contains("error:") } ?? lines.last ?? "")
    }
}
