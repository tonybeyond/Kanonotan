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
    /// Between two words of progress.
    private let beat: Int
    private let work = Mutex<[ID: Task<Void, Never>]>([:])

    init(version: String, beat: Int = 10, app: @escaping @Sendable (ControlRequest) async throws -> ControlReply, post: @escaping @Sendable (URLRequest) async throws -> (Data, Int), write: @escaping @Sendable (Data) -> Void) {
        (self.version, self.beat, self.app, self.post, self.write) = (version, beat, app, post, write)
    }

    /// With the app that listens at this socket, and the address that it tells.
    convenience init(version: String, socket: URL, write: @escaping @Sendable (Data) -> Void) {
        let session = Self.session()
        self.init(version: version, app: { try await Self.first(of: $0, at: socket) }, post: { request in
            let (data, answer) = try await session.data(for: request)
            return (data, (answer as? HTTPURLResponse)?.statusCode ?? 0)
        }, write: write)
    }

    /// Until the agent closes the input. What it asked is then dropped.
    static func run(version: String, socket: URL) {
        signal(SIGPIPE, SIG_IGN)
        let output = Mutex(FileHandle.standardOutput)
        let server = AgentServer(version: version, socket: socket) { line in output.withLock { try? $0.write(contentsOf: line + Data("\n".utf8)) } }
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
        guard !line.allSatisfy({ [0x20, 0x0D, 0x09, 0x0A].contains($0) }) else { return }
        guard let whole = try? JSONSerialization.jsonObject(with: line, options: .fragmentsAllowed) else { return fail(nil, -32700, "this is not JSON") }
        guard let message = whole as? [String: Any] else { return fail(nil, -32600, "one JSON object for each line") }
        guard let method = message["method"] as? String else {
            // The answer to a question, and none is ever asked.
            if message["result"] == nil, message["error"] == nil { fail(ID(message["id"]), -32600, "no method") }
            return
        }
        let parameters = message["params"] as? [String: Any] ?? [:]
        guard let id = ID(message["id"]) else {
            // With an id that is none, it waits for an answer all the same.
            if message["id"] != nil { return fail(nil, -32600, "an id is a text or a whole number") }
            if method == "notifications/cancelled", let id = ID(parameters["requestId"]) { work.withLock { $0[id] }?.cancel() }
            return
        }
        guard message["params"] == nil || message["params"] is [String: Any] else { return fail(id, -32602, "params is an object") }
        switch method {
        case "initialize":
            let asked = parameters["protocolVersion"] as? String
            reply(id, ["protocolVersion": asked.flatMap { Self.versions.contains($0) ? $0 : nil } ?? Self.versions[0], "capabilities": ["tools": [String: Any]()],
                       "serverInfo": ["name": "kanonotan", "title": "Kanonotan", "version": version], "instructions": Self.instructions])
        case "ping": reply(id, [:])
        case "tools/list": reply(id, ["tools": Self.tools])
        case "tools/call": call(id, parameters)
        default: fail(id, -32601, "unknown method")
        }
    }

    private func reply(_ id: ID, _ result: [String: Any]) { send(["id": id.value, "result": result]) }

    private func fail(_ id: ID?, _ code: Int, _ words: String) { send(["id": id?.value ?? NSNull(), "error": ["code": code, "message": words]]) }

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
            func text(_ name: String) throws -> String? {
                guard let value = arguments[name], !(value is NSNull) else { return nil }
                guard let text = value as? String else { throw Problem("\(name) is a text") }
                return text
            }
            guard let prompt = try text("prompt"), !prompt.allSatisfy(\.isWhitespace) else { throw Problem("ask needs a prompt") }
            (self.prompt, system) = (prompt, try text("system"))
            let name = (try text("computer") ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), all = ServeSettings.clientName
            // Another name would go to any of them, as with one computer.
            computer = name.isEmpty || name == all ? all : name.hasPrefix(all + "/") ? name : all + "/" + name
            limit = arguments["max_tokens"] as? Int
            if let asked = arguments["max_tokens"], !(asked is NSNull), (limit ?? 0) < 1 { throw Problem("max_tokens is a whole number, at least 1") }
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
        guard parameters["arguments"] == nil || parameters["arguments"] is [String: Any] else { return fail(id, -32602, "arguments is an object") }
        let arguments = parameters["arguments"] as? [String: Any] ?? [:], call: Call
        do {
            switch parameters["name"] as? String {
            case "swarm_status": call = .status
            case "ask": call = .ask(try Question(arguments))
            default: return fail(id, -32602, "unknown tool")
            }
        } catch { return tell(id, Self.words(error), isError: true) }
        let token = ID((parameters["_meta"] as? [String: Any])?["progressToken"])
        // Under the lock: the task would else end before it is known.
        let isNew = work.withLock { work in
            guard work[id] == nil else { return false }
            work[id] = Task { [self] in
                let telling = token.map { token in Task { await progress(token) } }
                let result = await Result { try await answer(call) }
                telling?.cancel()
                // Nothing more is said of it once it has its answer.
                await telling?.value
                self.work.withLock { $0[id] = nil }
                // Nobody waits for it any more.
                guard !Task.isCancelled else { return }
                switch result {
                case .success(let text): tell(id, text, isError: false)
                case .failure(let error): tell(id, Self.words(error), isError: true)
                }
            }
            return true
        }
        // Without the id, which would end the first one.
        if !isNew { fail(nil, -32600, "a request under way has this id") }
    }

    /// Some agents give up on a tool that says nothing.
    private func progress(_ token: ID) async {
        for count in 1... {
            try? await Task.sleep(for: .seconds(beat))
            guard !Task.isCancelled else { return }
            send(["method": "notifications/progress", "params": ["progressToken": token.value, "progress": count * beat, "message": "waiting for the answer, \(count * beat) s"]])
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
            case .port(let one, let isShared):
                // The only model would answer, whatever the name.
                guard isShared || question.computer == ServeSettings.clientName else { throw Problem("this Mac does not share the work now, and only its own model answers: leave computer out") }
                port = one
            case .refused(let why): throw Problem(why)
            default: throw Problem("this version of Kanonotan does not know this request")
            }
            try Task.checkCancellation()
            let (data, status) = try await post(question.request(to: port))
            guard status == 200, let answer = ModelAnswer(data) else { throw Problem(Self.refusal(in: data) ?? (status == 200 ? "the answer of the computer could not be read" : "the computer answered with the error \(status)")) }
            guard !answer.text.isEmpty else { throw Problem(answer.isCut ? "the model used all of max_tokens before its answer: ask for more" : "the model gave an empty answer") }
            return answer.isCut ? answer.text + "\n\n[Cut: the model reached the limit of its answer.]" : answer.text
        }
    }

    /// The reason that a server gives, in one of the usual shapes.
    private static func refusal(in data: Data) -> String? {
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return [(object?["error"] as? [String: Any])?["message"], object?["error"], object?["message"]].lazy.compactMap { $0 as? String }.first { !$0.isEmpty }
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
