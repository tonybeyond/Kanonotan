import Foundation
import Synchronization

/// `kanonotan mcp`: tells an agent which computers and models the user has, and puts its questions to them.
///
/// It speaks the Model Context Protocol, a line of JSON for each message, on its input and output. It changes nothing: no
/// model is started, stopped or downloaded from here.
final class AgentServer: Sendable {
    /// The last one first.
    static let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    enum ID: Hashable, Sendable {
        case number(Int), text(String)

        init?(_ value: Any?) {
            if let text = value as? String { self = .text(text) } else if let number = value as? Int { self = .number(number) } else { return nil }
        }

        var value: Any { switch self { case .number(let number): number; case .text(let text): text } }
    }

    private struct Problem: Error { let words: String; init(_ words: String) { self.words = words } }

    private let app: @Sendable (ControlRequest) async throws -> ControlReply
    private let post: @Sendable (URLRequest) async throws -> (Data, Int)
    private let write: @Sendable (Data) -> Void
    private let version: String
    private let work = Mutex<[ID: Task<Void, Never>]>([:])

    init(version: String, app: @escaping @Sendable (ControlRequest) async throws -> ControlReply, post: @escaping @Sendable (URLRequest) async throws -> (Data, Int), write: @escaping @Sendable (Data) -> Void) {
        (self.version, self.app, self.post, self.write) = (version, app, post, write)
    }

    /// Until the agent closes the input. What it asked is then dropped.
    static func run(version: String, socket: URL) {
        signal(SIGPIPE, SIG_IGN)
        let output = Mutex(FileHandle.standardOutput), session = session()
        let server = AgentServer(version: version, app: { try await first(of: $0, at: socket) }, post: { request in
            let (data, answer) = try await session.data(for: request)
            return (data, (answer as? HTTPURLResponse)?.statusCode ?? 0)
        }, write: { line in output.withLock { try? $0.write(contentsOf: line + Data("\n".utf8)) } })
        while let line = readLine() { server.take(Data(line.utf8)) }
        server.stop()
    }

    /// To this Mac alone, whatever the proxies of the system. A long answer comes all at once, after minutes.
    private static func session() -> URLSession {
        let settings = URLSessionConfiguration.ephemeral
        settings.connectionProxyDictionary = [:]
        (settings.timeoutIntervalForRequest, settings.timeoutIntervalForResource) = (3_600, 3_600)
        return URLSession(configuration: settings)
    }

    private static func first(of request: ControlRequest, at socket: URL) async throws -> ControlReply {
        try await withCheckedThrowingContinuation { done in
            Thread.detachNewThread {
                done.resume(with: Result {
                    var last: ControlReply?
                    try ControlSocket.ask(request, at: socket) { last = $0 }
                    guard let last else { throw Problem("Kanonotan closed before its answer") }
                    return last
                })
            }
        }
    }

    func stop() { for task in work.withLock({ $0.values.map(\.self) }) { task.cancel() } }

    // MARK: Messages

    func take(_ line: Data) {
        guard !line.allSatisfy({ $0 == 0x20 || $0 == 0x0D || $0 == 0x09 }) else { return }
        guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return send(["id": NSNull(), "error": ["code": -32700, "message": "this is not a JSON object"]]) }
        guard let method = message["method"] as? String else {
            // The answer to a question, and none is ever asked.
            if message["result"] == nil, message["error"] == nil { send(["id": NSNull(), "error": ["code": -32600, "message": "no method"]]) }
            return
        }
        let parameters = message["params"] as? [String: Any] ?? [:]
        guard let id = ID(message["id"]) else {
            if method == "notifications/cancelled", let id = ID(parameters["requestId"]) { work.withLock { $0[id] }?.cancel() }
            return
        }
        switch method {
        case "initialize":
            let asked = parameters["protocolVersion"] as? String
            reply(id, ["protocolVersion": asked.flatMap { Self.versions.contains($0) ? $0 : nil } ?? Self.versions[0], "capabilities": ["tools": [String: Any]()],
                       "serverInfo": ["name": "kanonotan", "title": "Kanonotan", "version": version], "instructions": Self.instructions])
        case "ping": reply(id, [:])
        case "tools/list": reply(id, ["tools": Self.tools])
        case "tools/call": call(id, parameters)
        default: send(["id": id.value, "error": ["code": -32601, "message": "unknown method"]])
        }
    }

    private func reply(_ id: ID, _ result: [String: Any]) { send(["id": id.value, "result": result]) }

    private func send(_ message: [String: Any]) {
        guard let line = try? JSONSerialization.data(withJSONObject: message.merging(["jsonrpc": "2.0"]) { old, _ in old }, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        write(line)
    }

    // MARK: Tools

    private enum Call: Sendable { case status, ask(Question) }

    private struct Question: Sendable {
        let computer: String
        let prompt: String
        let system: String?
        let limit: Int?

        init(_ arguments: [String: Any]) throws {
            guard let prompt = arguments["prompt"] as? String, !prompt.allSatisfy(\.isWhitespace) else { throw Problem("ask needs a prompt") }
            (self.prompt, system) = (prompt, arguments["system"] as? String)
            let name = (arguments["computer"] as? String ?? "").trimmingCharacters(in: .whitespaces).lowercased(), all = ServeSettings.clientName
            // Another name would go to any of them, as with one computer.
            computer = name.isEmpty || name == all ? all : name.hasPrefix(all + "/") ? name : all + "/" + name
            limit = arguments["max_tokens"] as? Int
            if let limit, limit < 1 { throw Problem("max_tokens is at least 1") }
        }

        func request(to port: Int) throws -> URLRequest {
            guard let url = URL(string: "http://127.0.0.1:\(port)/v1/chat/completions") else { throw Problem("no address") }
            var messages = [["role": "user", "content": prompt]]
            if let system, !system.isEmpty { messages.insert(["role": "system", "content": system], at: 0) }
            var body: [String: Any] = ["model": computer, "messages": messages, "stream": false]
            if let limit { body["max_tokens"] = limit }
            var request = URLRequest(url: url)
            (request.httpMethod, request.httpBody) = ("POST", try JSONSerialization.data(withJSONObject: body))
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            return request
        }
    }

    private func call(_ id: ID, _ parameters: [String: Any]) {
        let arguments = parameters["arguments"] as? [String: Any] ?? [:], call: Call
        do {
            switch parameters["name"] as? String {
            case "swarm_status": call = .status
            case "ask": call = .ask(try Question(arguments))
            default: return send(["id": id.value, "error": ["code": -32602, "message": "unknown tool"]])
            }
        } catch { return tell(id, Self.words(error), isError: true) }
        let token = ID((parameters["_meta"] as? [String: Any])?["progressToken"])
        // Under the lock: the task would else end before it is known.
        work.withLock { work in
            work[id] = Task { [self] in
                let telling = token.map { token in Task { await progress(token) } }
                let result = await Result { try await answer(call) }
                telling?.cancel()
                self.work.withLock { $0[id] = nil }
                // Nobody waits for it any more.
                guard !Task.isCancelled else { return }
                switch result {
                case .success(let text): tell(id, text, isError: false)
                case .failure(let error): tell(id, Self.words(error), isError: true)
                }
            }
        }
    }

    /// Some agents give up on a tool that says nothing.
    private func progress(_ token: ID) async {
        for count in 1... {
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            send(["method": "notifications/progress", "params": ["progressToken": token.value, "progress": count * 10, "message": "waiting for the answer, \(count * 10) s"]])
        }
    }

    private func tell(_ id: ID, _ text: String, isError: Bool) { reply(id, ["content": [["type": "text", "text": text]], "isError": isError]) }

    private func answer(_ call: Call) async throws -> String {
        switch call {
        case .status:
            switch try await app(ControlRequest(.status)) {
            case .status(let status): return try status.json()
            case .refused(let why): throw Problem(why)
            default: throw Problem("this version of Kanonotan does not know this request")
            }
        case .ask(let question):
            let port: Int
            switch try await app(ControlRequest(.port)) {
            case .port(let one): port = one
            case .refused(let why): throw Problem(why)
            default: throw Problem("this version of Kanonotan does not know this request")
            }
            let (data, status) = try await post(question.request(to: port))
            guard status == 200, let answer = ModelAnswer(data) else { throw Problem(Self.refusal(in: data) ?? "the computer answered with the error \(status)") }
            guard !answer.text.isEmpty else { throw Problem(answer.isCut ? "the model used all of max_tokens before its answer: ask for more" : "the model gave an empty answer") }
            return answer.isCut ? answer.text + "\n\n[Cut: the model reached the limit of its answer.]" : answer.text
        }
    }

    /// The reason that a server gives, in one of the usual shapes.
    private static func refusal(in data: Data) -> String? {
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return ((object?["error"] as? [String: Any])?["message"] ?? object?["error"] ?? object?["message"]) as? String
    }

    private static func words(_ error: any Error) -> String {
        switch error {
        case let problem as Problem: problem.words
        case ControlSocket.Failure.noApp: "Kanonotan is not open. The user can open it with: open -a Kanonotan"
        case let error as URLError where error.code == .cannotConnectToHost: "no model runs in Kanonotan now"
        default: error.localizedDescription
        }
    }

    // MARK: What the agent reads

    static let instructions = """
        Kanonotan runs language models on the user's own computers. Call swarm_status to see which computers answer, with which model, context and speed, \
        then ask to give one of them a self-contained task. The prompt stays on the user's computers. These models see neither this conversation nor any \
        file: put all they need in the prompt, and check what they answer.
        """

    private static var tools: [[String: Any]] { [
        ["name": "swarm_status", "title": "Computers and models",
         "description": "Lists the user's computers that run a local model with Kanonotan: the model each runs, its context in tokens, its measured reading and writing speed, the requests under way, the memory, processor and graphics in use, and the other models it holds. Starting one of those is up to the user.",
         "inputSchema": ["type": "object", "properties": [String: Any](), "additionalProperties": false] as [String: Any],
         "annotations": ["readOnlyHint": true, "openWorldHint": false]],
        ["name": "ask", "title": "Ask a local model",
         "description": "Puts one question to a model on the user's own computers and returns its answer. It keeps nothing from one call to the next and has no tools. Several calls at once go to several computers. A long answer may take minutes.",
         "inputSchema": ["type": "object", "required": ["prompt"], "additionalProperties": false, "properties": [
            "prompt": ["type": "string", "description": "The whole task, with all the text it needs."],
            "computer": ["type": "string", "description": "A name from swarm_status, such as kanonotan/office-pc, for that computer alone. Left out, Kanonotan chooses the one that should answer first."],
            "system": ["type": "string", "description": "Instructions for the model, if any."],
            "max_tokens": ["type": "integer", "minimum": 1, "description": "The longest answer, reasoning included. Left out, the model decides."],
         ] as [String: Any]] as [String: Any],
         "annotations": ["readOnlyHint": true, "openWorldHint": false]],
    ] }
}

private extension Result where Failure == any Error {
    init(_ work: () async throws -> Success) async { do { self = .success(try await work()) } catch { self = .failure(error) } }
}
