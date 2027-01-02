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

    /// The latest whole answer: llama.cpp does not count what a cancelled request took from the cache.
    init?(from journal: RequestJournal) {
        guard let last = journal.entries.last(where: { $0.step == .done && $0.cached != nil && $0.prompt > 0 }) else { return nil }
        (cached, total) = (min(last.cached ?? 0, last.prompt), last.prompt)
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

    public private(set) var state = State.stopped { didSet { if state != oldValue { changed(oldValue, state) } } }
    /// Called at each change of the state.
    @ObservationIgnored public var changed: (State, State) -> Void = { _, _ in }
    /// What serves it, or did.
    public private(set) var engine = Engine.splash
    /// llama.cpp counts the time in its log from its start.
    @ObservationIgnored private var startDate = Date.now
    /// The model served, or the last one that was.
    public private(set) var model: String?
    /// That model, when it is another app's or in a folder of the user's.
    public private(set) var local: LocalModel?
    /// Where the apps find it.
    public private(set) var port = 8000
    /// Where Splash itself listens: the same, unless a relay stands between.
    public private(set) var enginePort = 8000
    /// Whether the next start keeps the text of the requests, which only a relay can see.
    @ObservationIgnored public var keepsTexts: () -> Bool = { false }
    /// Ports that others of the app use.
    @ObservationIgnored public var takenPorts: () -> Set<Int> = { [] }
    public private(set) var recorder: TextRecorder?
    @ObservationIgnored private var relay: Relay?
    /// What the apps of this Mac are told instead of an answer, while another Mac is the one to ask. Nil lets them in.
    @ObservationIgnored public var refusal: String? { didSet { relay?.refuse(with: refusal) } }
    /// Whether the apps still reach Splash itself: a start is needed for a relay to stand between.
    public var isOpenDespiteRefusal: Bool { refusal != nil && isRunning && relay == nil }
    /// Whether nobody waits for an answer, as last heard.
    public var isIdle: Bool { latest?.activeRequests ?? 0 == 0 }
    public private(set) var status: ServerStatus?
    /// For the latest request, or the few that came together.
    public private(set) var lastCacheUse: CacheUse?
    /// The latest mistake in the settings of an app that uses the server.
    public private(set) var clientMistake: ClientMistake?
    /// Called with what a running model shows of itself.
    @ObservationIgnored public var learned: (String, ModelFacts) -> Void = { _, _ in }
    public enum Finding: Sendable {
        case speed(reading: Double?, writing: Double?)
        case tools(ToolScore)
    }

    /// Called with the result of a test that the user asked for, not of a comparison.
    @ObservationIgnored public var found: (String, Finding) -> Void = { _, _ in }
    /// As last shown; `journal` is ahead of it while nobody looks.
    public private(set) var requests = RequestJournal()
    @ObservationIgnored public private(set) var journal = RequestJournal()
    @ObservationIgnored private var latest: ServerStatus? {
        didSet { if let latest, let new = engine == .llama ? CacheUse(from: journal) : CacheUse(from: oldValue, to: latest), new != lastCacheUse { lastCacheUse = new } }
    }
    @ObservationIgnored private var published = ContinuousClock.now
    /// Whether a window of the app is on screen. Without one, the figures change rarely: each change has the views computed again, even those of a closed window.
    @ObservationIgnored public var isSeen = false { didSet { if isSeen, !oldValue { publish() } } }
    /// How long a server may stay without a request before it stops; nil for as long as the app.
    @ObservationIgnored public var idleLimit: () -> Duration? = { nil }
    /// Whether the last one stopped for that.
    public private(set) var stoppedIdle = false
    public let log: URL
    private let records: URL
    private let links: LocalLinks
    public enum Testing: Hashable, Sendable {
        case speed
        case tools(done: Int)
        /// A comparison asks, and shows it on its own page.
        case comparison
    }

    /// Those of the tool test. A test that runs keeps the ones it began with.
    public var toolQuestions: [ToolQuestion] = ToolQuestion.standard
    /// The test that runs, and why the last one failed.
    public private(set) var testing: Testing?
    public private(set) var testFailure: String?
    @ObservationIgnored private var test: Task<Void, Never>?
    private var program: Program?
    @ObservationIgnored private var retry: (() -> Void)?
    /// Those that the model started with.
    public private(set) var settings = ServeSettings()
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
    /// For the app itself, whose tests are not the requests of an agent.
    var address: String { "http://127.0.0.1:\(enginePort)" }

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

    /// Serves the files of a model with llama.cpp. `local` is nil for a model of Splash's own list.
    public func start(_ model: String, local: LocalModel?, files: LocalModel, port: Int, settings: ServeSettings, runtime: LlamaRuntime) {
        guard program == nil else { return }
        begin(model, local: local, port: port, settings: settings, engine: .llama)
        launch { [self] output in
            // Splash itself refuses the pages of the web and the names it is not told; llama.cpp does not.
            try relay(.guarded)
            let target = try links.target(of: files, textOnly: settings.textOnly)
            let command = runtime.serve(files: target, parts: files.files, maximumContext: files.shape?.maximumContext, port: enginePort, settings: settings, owner: ProcessInfo.processInfo.processIdentifier)
            return try Program(command, log: output)
        }
    }

    private func start(_ model: String, local: LocalModel?, port: Int, settings: ServeSettings, hasRoom: Bool, runtime: SplashRuntime) {
        guard program == nil else { return }
        var again: (() -> Void)?
        var settings = settings
        if settings.wholeInMemory == nil, hasRoom {
            // Other apps may hold that room: then Splash decides what stays on the SSD, as it does by itself.
            again = { [self, settings] in start(model, local: local, port: port, settings: settings, hasRoom: false, runtime: runtime) }
            settings.wholeInMemory = true
        }
        begin(model, local: local, port: port, settings: settings, engine: .splash)
        retry = again
        var speedUp: URL?
        if let chosen = settings.speedUpModel.flatMap(SpeedUpModel.init) {
            speedUp = chosen.files
            if speedUp == nil {
                if case .repository(let name) = chosen { absentSpeedUp = name }
                state = .failed("error: the speed-up model \(settings.speedUpModel ?? "") is not on this Mac")
                return
            }
        }
        launch { [self] output in
            if keepsTexts() || refusal != nil { try relay(.thisMac) }
            let files = try local.map { try links.target(of: $0, textOnly: settings.textOnly) }
            let command = runtime.serve(model, files: files, speedUp: speedUp, port: enginePort, settings: settings, owner: ProcessInfo.processInfo.processIdentifier)
            return try Program(command, log: output)
        }
    }

    private func begin(_ model: String, local: LocalModel?, port: Int, settings: ServeSettings, engine: Engine) {
        (retry, self.engine, startDate) = (nil, engine, .now)
        (self.model, self.local, self.port, status, state) = (model, local, port, nil, .starting(nil))
        (self.settings, facts, testFailure, countsTools) = (settings, ModelFacts(), nil, false)
        (lastCacheUse, clientMistake) = (nil, nil)
        (journal, latest, stoppedIdle) = (RequestJournal(), nil, false)
        requests = journal
        (absentSpeedUp, enginePort, recorder) = (nil, port, nil)
    }

    private func relay(_ reach: Relay.Reach) throws {
        guard let free = Relay.freePort(from: port + 1, except: takenPorts()) else { throw Relay.Failure(port: port + 1, reason: "all are in use") }
        let recorder = keepsTexts() ? TextRecorder() : nil
        relay = try Relay(port: port, reach: reach, target: free, recorder: recorder)
        relay?.refuse(with: refusal)
        (enginePort, self.recorder) = (free, recorder)
    }

    private func launch(_ run: (FileHandle) throws -> Program) {
        do {
            try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: log)
            let output = try FileHandle(forWritingTo: log)
            defer { try? output.close() }
            let program = try run(output)
            self.program = program
            let following = Task { await follow(program.pid) }
            Task {
                _ = await program.exit.value
                following.cancel()
                ended(program.pid)
            }
        } catch {
            closeRelay()
            state = .failed(error.localizedDescription)
        }
    }

    private func closeRelay() {
        relay?.stop()
        relay = nil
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
            let before = await readStatus()
            _ = try await answer(to: fresh(Self.speedTest(model: model)))
            guard let after = await readStatus(), !Task.isCancelled else { return }
            latest = after
            publish()
            let reading = Self.speed(from: (before?.tokensRead ?? 0, before?.readingTokensPerSecond), to: (after.tokensRead, after.readingTokensPerSecond))
            let writing = Self.speed(from: (before?.tokensWritten ?? 0, before?.tokensPerSecond), to: (after.tokensWritten, after.tokensPerSecond))
            if reading != nil || writing != nil { found(model, .speed(reading: reading, writing: writing)) }
            if countsTools, before != nil {
                (facts.reading, facts.writing) = (reading ?? facts.reading, writing ?? facts.writing)
                learned(model, facts)
            } else {
                await learn(from: after)
            }
        }
    }

    /// Asks for what only a tool can tell, and counts the right calls.
    public func testTools() {
        run(.tools(done: 0)) { [self] model in
            found(model, .tools(try await toolScore(of: model) { testing = .tools(done: $0) }))
        }
    }

    private func toolScore(of model: String, progress: (Int) -> Void) async throws -> ToolScore {
        countsTools = true
        let questions = toolQuestions
        var score = ToolScore(total: questions.count), missed: [String] = []
        for (index, question) in questions.enumerated() {
            let data = try await answer(to: ToolTest.request(question, model: model))
            switch ToolTest.outcome(of: data, to: question) {
            case .right: score.right += 1
            case .withoutTool:
                score.withoutTool += 1
                missed.append(question.text)
            case .wrong: missed.append(question.text)
            case nil: throw TestFailure(message: Self.message(in: data))
            }
            // The server may have changed hands during the wait.
            guard self.model == model, !Task.isCancelled else { throw CancellationError() }
            progress(index + 1)
        }
        score.isCustom = ToolQuestion.same(questions, ToolQuestion.standard) ? nil : true
        score.missed = missed.isEmpty ? nil : missed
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
        let data = try await answer(to: fresh(ModelAnswer.request(question, model: model)))
        guard let answer = ModelAnswer(data) else { throw TestFailure(message: Self.message(in: data)) }
        return answer
    }

    /// A prompt llama.cpp must read whole, where Splash goes by the `cache_salt`.
    private func fresh(_ body: Data) throws -> Data {
        guard engine == .llama, var object = try JSONSerialization.jsonObject(with: body) as? [String: Any] else { return body }
        object["cache_prompt"] = false
        return try JSONSerialization.data(withJSONObject: object)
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
        let end = state == .stopping ? State.stopped : .failed(failure(of: pid))
        (program, status, latest) = (nil, nil, nil)
        closeRelay()
        journal.end()
        requests = journal
        cancelTest()
        // Before the state tells a failure that the second start may well repair.
        if case .failed(let reason) = end, reason.localizedCaseInsensitiveContains("memory"), let retry { retry() } else { state = end }
    }

    private func failure(of pid: Int32) -> String {
        switch engine {
        case .splash: record(of: pid)?.failure ?? Self.lastError(in: log)
        case .llama: LlamaRuntime.failure(in: (try? String(contentsOf: log, encoding: .utf8)) ?? "")
        }
    }

    public func forgetClientMistake() { clientMistake = nil }

    private func follow(_ pid: Int32) async {
        var lines = NewLines(of: log)
        // A Mac asleep has no idle server.
        let clock = SuspendingClock()
        var lastUse = clock.now, seen = -1
        while !Task.isCancelled {
            let began = clock.now
            if engine == .llama {
                if case .starting = state, await isHealthy(), case .starting = state { state = .ready }
            } else if let record = record(of: pid), state != .stopping {
                switch record.phase {
                case .starting, .loading: state = .starting(nil)
                case .warming: state = .starting(record.progress)
                case .ready: (state, retry) = (.ready, nil)
                case .recovering:
                    if state != .recovering {
                        journal.restart()
                        requests = journal
                    }
                    state = .recovering
                case .failed, nil: break
                }
            }
            if state == .ready, let latest = await readStatus(), state == .ready, !Task.isCancelled {
                self.latest = latest
                let new = lines.read()
                for line in new { if engine == .llama { journal.take(llama: line, since: startDate) } else { journal.take(line: line) } }
                journal.take(latest)
                // The menu bar tells whether the model writes, even without a window.
                if isSeen || status == nil || journal.running.isEmpty != requests.running.isEmpty || .now - published >= .seconds(5) { publish() }
                if let mistake = new.compactMap({ ClientMistake(line: $0) }).last { clientMistake = mistake }
                await learn(from: latest)
                if latest.activeRequests > 0 || testing != nil || journal.count != seen { (lastUse, seen) = (clock.now, journal.count) }
                if let limit = idleLimit(), clock.now - lastUse >= limit, state == .ready, !Task.isCancelled {
                    stoppedIdle = true
                    Task { await stop() }
                    return
                }
            }
            let pause: Duration = state != .ready ? .milliseconds(400) : latest?.activeRequests ?? 0 > 0 || isSeen && !journal.paces.isEmpty ? .seconds(1) : .seconds(2)
            // From one beginning to the next, or a second would now and then be missing in the charts.
            try? await Task.sleep(until: began + pause, clock: clock)
        }
    }

    /// Only what changed: the views that show it are computed again each time.
    private func publish() {
        published = .now
        if let latest, !latest.tellsTheSame(as: status) { status = latest }
        if requests != journal { requests = journal }
    }

    /// It answers 503 until the model is loaded.
    private func isHealthy() async -> Bool {
        guard let url = URL(string: address + "/health") else { return false }
        return (try? await Self.session.data(for: URLRequest(url: url, timeoutInterval: 3)).1 as? HTTPURLResponse)?.statusCode == 200
    }

    private func readStatus() async -> ServerStatus? {
        guard engine == .llama else { return await fetch("/status").flatMap(ServerStatus.init) }
        guard let program else { return nil }
        let memory = ServerStatus.memory(of: program.pid)
        // Asked for its figures, it would never take a pause. Its log tells when a request comes.
        if settings.llamaPauseMinutes != nil, let latest, latest.requests.isEmpty, journal.running.isEmpty, latest.completedRequests == journal.count,
           let now = await fetch("/props").flatMap(LlamaProperties.init) {
            return latest.resting(isAsleep: now.isAsleep, memory: memory)
        }
        guard let metrics = await fetch("/metrics") else { return nil }
        return ServerStatus(metrics: metrics, slots: await fetch("/slots"), completed: journal.count - journal.running.count, memory: memory)
    }

    private func record(of pid: Int32) -> ServeRecord? {
        guard let data = try? Data(contentsOf: records.appending(path: "serve-\(enginePort).json")),
              let record = ServeRecord(data), record.pid == pid else { return nil }
        return record
    }

    private func learn(from status: ServerStatus) async {
        guard let model else { return }
        var reasoning: Reasoning?
        // With an effort for every request, Splash no longer tells what the model knows.
        if engine == .llama {
            if facts.reasoning == nil { reasoning = await fetch("/props").flatMap(LlamaProperties.init)?.reasoning }
        } else if facts.reasoning == nil, !(settings.effortForAll && settings.reasoningEffort != nil), let data = await fetch("/v1/models") {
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
