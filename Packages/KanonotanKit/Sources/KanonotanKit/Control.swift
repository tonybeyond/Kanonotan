import Foundation

/// What the `kanonotan` command asks the app, as one line of JSON.
public struct ControlRequest: Codable, Hashable, Sendable {
    public enum Command: String, Codable, Sendable { case models, compare, status, port }

    public var command: Command
    public var models: [String] = []
    public var question = ""
    public var testsTools = true

    public init(_ command: Command, models: [String] = [], question: String = "", testsTools: Bool = true) {
        (self.command, self.models, self.question, self.testsTools) = (command, models, question, testsTools)
    }
}

/// What the app answers, one line of JSON each: any number of steps, then one of the others.
public enum ControlReply: Codable, Hashable, Sendable {
    case step(String)
    case models([String])
    case comparison(ComparisonReport)
    case status(SwarmStatus)
    /// Where the questions of this Mac go, and whether its other computers answer there too.
    case port(Int, isShared: Bool)
    case refused(String)
}

extension Comparison {
    /// Where it stands, in a line for the command.
    public var progress: String? {
        guard isRunning, let entry = entries.last(where: { $0.step != .waiting }) else { return nil }
        return switch entry.step {
        case .starting: "\(entry.model): starting"
        case .answering: "\(entry.model): answering"
        case .testing(let done): "\(entry.model): tools, \(done) of \(toolQuestions)"
        case .waiting, .done, .failed, .stopped: nil
        }
    }

    /// The steps of the comparison that `task` runs, then its report. It is cancelled when the stream is dropped.
    public func replies(of task: Task<[Entry], Never>, question: String, names: [String]) -> AsyncStream<ControlReply> {
        let (stream, replies) = AsyncStream.makeStream(of: ControlReply.self)
        let telling = Task {
            var last: String?
            while !Task.isCancelled {
                if let progress, progress != last { replies.yield(.step(progress)); last = progress }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
        Task {
            let entries = await task.value
            telling.cancel()
            replies.yield(.comparison(ComparisonReport(question: question, names: names, entries: entries)))
            replies.finish()
        }
        replies.onTermination = { if case .cancelled = $0 { task.cancel() } }
        return stream
    }
}

/// A comparison, for a program to read.
public struct ComparisonReport: Codable, Hashable, Sendable {
    public enum Result: String, Codable, Sendable { case done, failed, stopped }

    public struct Tools: Codable, Hashable, Sendable {
        public let right, withoutTool, total: Int
        /// With questions of the user's own.
        public let ownQuestions: Bool?
        public let missed: [String]?
    }

    public struct Model: Codable, Hashable, Sendable {
        public let model: String
        public let result: Result
        public let error: String?
        public let answer: String?
        public let isCut: Bool?
        public let secondsToFirstWord: Double?
        public let tokensWritten: Int?
        public let tokensPerSecond: Double?
        public let tools: Tools?
    }

    public let question: String
    public let models: [Model]
    public var isDone: Bool { models.allSatisfy { $0.result == .done } }

    /// `names` are those asked for: a cancelled comparison forgets the models that did not answer.
    public init(question: String, names: [String], entries: [Comparison.Entry]) {
        self.question = question
        models = names.enumerated().map { index, name in
            let entry = entries.first { $0.id == index }
            var result = Result.stopped, error: String?
            switch entry?.step {
            case .done: result = .done
            case .failed(let reason): (result, error) = (.failed, reason)
            default: break
            }
            let answer = entry?.answer
            return Model(model: name, result: result, error: error, answer: answer?.text, isCut: answer?.isCut,
                         secondsToFirstWord: answer?.wait, tokensWritten: answer?.tokensWritten, tokensPerSecond: answer?.writingSpeed,
                         tools: entry?.tools.map { Tools(right: $0.right, withoutTool: $0.withoutTool, total: $0.total, ownQuestions: $0.isCustom, missed: $0.missed) })
        }
    }
}

/// The `kanonotan` command: the app's own program, under another name or with one of these words.
public enum ControlCommand {
    public static let usage = """
        Usage:
          kanonotan models                                     List the models that can be compared
          kanonotan compare [--no-tools] <model> <model> <question>
                                                               Ask two models the same question
          kanonotan status                                     Tell what each of your computers runs and uses
          kanonotan mcp                                        Serve an agent, which starts this by itself

        Kanonotan must be open, and no model may run for a comparison. The answers come as JSON; the
        steps go to the error output. A comparison takes several minutes: it stops if this command is stopped.
        --no-tools skips the questions that need a tool.
        """

    struct Misuse: Error { let message: String }

    /// Whether these arguments, with the program's own name first, are for the command and not for the app.
    public static func isMeant(by arguments: [String]) -> Bool {
        if arguments.first.map({ URL(filePath: $0).lastPathComponent }) == "kanonotan" { return true }
        return arguments.count > 1 && ["models", "compare", "status", "mcp", "help", "--help", "-h"].contains(arguments[1])
    }

    /// Nil to show the usage.
    static func request(_ arguments: [String]) throws -> ControlRequest? {
        switch arguments.first {
        case nil, "help", "--help", "-h": return nil
        case "models":
            guard arguments.count == 1 else { throw Misuse(message: "models takes no argument") }
            return ControlRequest(.models)
        case "status":
            guard arguments.count == 1 else { throw Misuse(message: "status takes no argument") }
            return ControlRequest(.status)
        case "compare":
            var words = Array(arguments.dropFirst())
            // Before the models only: a question may hold anything.
            let testsTools = words.first != "--no-tools"
            if !testsTools { words.removeFirst() }
            if words.first == "--help" || words.first == "-h" { return nil }
            if let option = words.first, option.hasPrefix("-") { throw Misuse(message: "unknown option \(option)") }
            guard words.count == 3 else { throw Misuse(message: "compare takes two models and a question between quotes") }
            return ControlRequest(.compare, models: Array(words.prefix(2)), question: words[2], testsTools: testsTools)
        case let other?: throw Misuse(message: "unknown command \(other)")
        }
    }

    /// Runs the command and returns its exit code: 0 when all went well, 2 for a misuse, else 1.
    public static func run(_ arguments: [String], socket: URL) -> Int32 {
        func tell(_ text: String) { try? FileHandle.standardError.write(contentsOf: Data((text + "\n").utf8)) }
        func show(_ text: String) throws { try FileHandle.standardOutput.write(contentsOf: Data((text + "\n").utf8)) }
        do {
            if arguments.dropFirst().first == "mcp" {
                guard arguments.count == 2 else { throw Misuse(message: "mcp takes no argument") }
                AgentServer.run(version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0", socket: socket)
                return 0
            }
            guard let request = try request(Array(arguments.dropFirst())) else { try show(usage); return 0 }
            var code: Int32?
            try ControlSocket.ask(request, at: socket) { reply in
                switch reply {
                case .step(let step): tell(step)
                case .models(let models):
                    if models.isEmpty { tell("No model to compare. Download one in Kanonotan.") } else { try show(models.joined(separator: "\n")) }
                    code = 0
                case .comparison(let report): try show(json(report)); code = report.isDone ? 0 : 1
                case .status(let status): try show(status.json()); code = 0
                case .port(let port, _): try show(String(port)); code = 0
                case .refused(let reason): tell("error: " + reason); code = 1
                }
            }
            if let code { return code }
            tell("error: Kanonotan closed before its answer")
        } catch let misuse as Misuse {
            tell("error: \(misuse.message)\n\n\(usage)")
            return 2
        } catch ControlSocket.Failure.noApp {
            tell("error: Kanonotan is not open. Open it first: open -a Kanonotan")
        } catch {
            tell("error: \(error.localizedDescription)")
        }
        return 1
    }

    static func json(_ report: ComparisonReport) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return String(decoding: try encoder.encode(report), as: UTF8.self)
    }

    /// The place of the model asked for among `known`, by its title or by a name that only one has.
    public static func place(of asked: String, in known: [(name: String, title: String)]) -> Int? {
        if let exact = known.firstIndex(where: { $0.title == asked }) { return exact }
        let named = known.indices.filter { known[$0].name.caseInsensitiveCompare(asked) == .orderedSame }
        return named.count == 1 ? named[0] : nil
    }
}
