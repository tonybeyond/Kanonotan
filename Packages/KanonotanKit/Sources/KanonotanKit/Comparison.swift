import Foundation
import Observation

/// What a model answered, and how fast.
public struct ModelAnswer: Hashable, Sendable {
    public let text: String
    /// Whether it reached the limit before its end.
    public let isCut: Bool
    public let tokensWritten: Int
    public let writingSpeed: Double?
    /// Until the first word, in seconds.
    public let wait: Double?

    static let limit = 1500

    /// Nil for an answer that is not one.
    public init?(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choice = (object["choices"] as? [[String: Any]])?.first, let message = choice["message"] as? [String: Any] else { return nil }
        text = (message["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        isCut = choice["finish_reason"] as? String == "length"
        let timings = object["timings"] as? [String: Any]
        tokensWritten = (timings?["predicted_n"] as? NSNumber)?.intValue ?? 0
        writingSpeed = (timings?["predicted_per_second"] as? NSNumber)?.doubleValue.nonZero
        wait = (timings?["prompt_ms"] as? NSNumber)?.doubleValue.nonZero.map { $0 / 1000 }
    }

    static func request(_ question: String, model: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            // As the coding agents ask by default, and as the tool test does.
            "model": model, "max_tokens": limit, "reasoning_effort": "none",
            // Else a question asked again would find its prompt in the cache.
            "cache_salt": UUID().uuidString,
            "messages": [["role": "user", "content": question]],
        ] as [String: Any])
    }
}

private extension Double {
    var nonZero: Double? { self > 0 ? self : nil }
}

/// Asks models the same question, one after the other: this Mac's memory rarely holds two.
@MainActor @Observable public final class Comparison {
    public enum Step: Hashable, Sendable {
        case waiting, starting, answering
        /// With how many questions of the tool test are answered.
        case testing(done: Int)
        case done
        case failed(String)
        /// By the user, or with the server, which ends the comparison.
        case stopped
    }

    public struct Entry: Identifiable, Sendable {
        public let id: Int
        public let model: String
        /// Of its settings; nil for the usual ones.
        public let profile: String?
        public internal(set) var step = Step.waiting
        /// It stays when the tool test after it fails.
        public internal(set) var answer: ModelAnswer?
        public internal(set) var tools: ToolScore?
    }

    public private(set) var entries: [Entry] = []
    /// The question of these answers.
    public private(set) var question = ""
    public private(set) var isRunning = false
    /// How many questions its tool test has.
    public private(set) var toolQuestions = 0
    @ObservationIgnored private var task: Task<[Entry], Never>?

    public init() {}

    /// Each model comes with what starts it on `server`, which is stopped before the first and after the last.
    /// Returns the task of this comparison, whose value is its entries, or nil when another one runs.
    @discardableResult public func run(_ question: String, testsTools: Bool, on server: ServerController, profiles: [String?] = [],
                                       models: [(name: String, start: @MainActor () -> Void)]) -> Task<[Entry], Never>? {
        guard !isRunning else { return nil }
        (self.question, isRunning, toolQuestions) = (question, true, server.toolQuestions.count)
        entries = models.enumerated().map { Entry(id: $0.offset, model: $0.element.name, profile: $0.offset < profiles.count ? profiles[$0.offset] : nil) }
        let task = Task {
            for (index, model) in models.enumerated() where !Task.isCancelled {
                await Self.free(server)
                guard !Task.isCancelled else { break }
                entries[index].step = .starting
                model.start()
                do {
                    try await Self.ready(server, model: model.name)
                    entries[index].step = .answering
                    entries[index].answer = try await server.ask(question)
                    if testsTools {
                        entries[index].step = .testing(done: 0)
                        entries[index].tools = try await server.scoreTools { entries[index].step = .testing(done: $0) }
                    }
                    entries[index].step = .done
                    // Splash lets the last answer end before it stops.
                    if [.stopping, .stopped].contains(server.state) { break }
                } catch {
                    if Task.isCancelled { break }
                    if error is CancellationError || [.stopping, .stopped].contains(server.state) {
                        entries[index].step = .stopped
                        break
                    }
                    entries[index].step = .failed(ServerController.words(error))
                }
            }
            await Self.free(server)
            // Cancelled: what has no answer goes, and an answer stays without its test.
            entries.removeAll { [.waiting, .starting, .answering].contains($0.step) }
            for index in entries.indices { if case .testing = entries[index].step { entries[index].step = .stopped } }
            isRunning = false
            return entries
        }
        self.task = task
        return task
    }

    public func cancel() { task?.cancel() }

    /// Waits for the end of a cancelled comparison, while its model stops; not for one that goes on.
    public func ending() async { if let task, task.isCancelled { _ = await task.value } }

    private static func free(_ server: ServerController) async {
        await server.stop()
        // Its end is noted just after; no cancellation here, or the next start would be refused.
        while server.isRunning { await Task.yield() }
    }

    private static func ready(_ server: ServerController, model: String) async throws {
        while server.state != .ready {
            if case .failed(let reason) = server.state { throw ServerController.TestFailure(message: reason) }
            // Stopped by the user, or taken by another model.
            guard server.isRunning, server.model == model, server.state != .stopping else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard server.model == model else { throw CancellationError() }
    }
}
