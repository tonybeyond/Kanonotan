import Foundation
import Synchronization

/// What an agent sent and what the model answered.
public struct RequestText: Identifiable, Equatable, Sendable {
    public struct Message: Equatable, Sendable {
        /// `system`, `user`, `assistant`, `tool`, or as the agent names it.
        public let role: String
        public let text: String

        public init(role: String, text: String) { (self.role, self.text) = (role, text) }
    }

    public let id: Int
    public let date: Date
    /// The program that asks, as it names itself.
    public let sender: String?
    /// The address of the computer that asks, when it is another one.
    public let origin: String?
    public internal(set) var messages: [Message] = []
    /// How many tools the agent offers.
    public internal(set) var tools = 0
    public internal(set) var thinking = ""
    public internal(set) var answer = ""
    /// The tools the model asked for, with what it gave them.
    public internal(set) var calls: [Message] = []
    /// The server's words when it refused.
    public internal(set) var failure: String?
    public internal(set) var isOver = false
    /// Of the prompt, once the server told; it finds the request in the journal.
    var prompt: Int64?
    /// Where the server tells them.
    var cached: Int64?, written: Int64?

    /// All but who asked, when, and how much. The calls stay, empty: the reader of the answer knows each by its place.
    mutating func forget() { (messages, thinking, answer, calls) = ([], "", "", calls.map { _ in Message(role: "", text: "") }) }

    var size: Int { messages.reduce(answer.utf8.count + thinking.utf8.count) { $0 + $1.text.utf8.count } }
}

/// Reads the texts that pass through a relay. They stay in memory, and only the latest.
public final class TextRecorder: Sendable {
    private struct Work {
        var text: RequestText
        var body = Data()
        let length: Int
        var reply = ReplyReader()
    }

    private struct State {
        var count = 0
        var works: [Work] = []
    }

    static let limit = 50, traceLimit = 200, sizeLimit = 30_000_000, bodyLimit = 64_000_000
    private let state = Mutex(State())
    private let keepsText: Bool

    /// Without the text, only who asked, when, and the size of the prompt stay.
    public init(keepsText: Bool = true) { self.keepsText = keepsText }

    /// The oldest first.
    public var texts: [RequestText] { state.withLock { $0.works.map(\.text) } }

    /// Those that run go on.
    public func clear() { state.withLock { $0.works.removeAll(where: \.text.isOver) } }

    /// Nil for a request that asks the model nothing.
    func begin(_ head: HTTPHead, from origin: String? = nil, at date: Date = .now) -> Int? {
        guard head.method == "POST", ["/chat/completions", "/completions", "/messages", "/responses"].contains(where: head.path.hasSuffix),
              let length = head.values("content-length").first.flatMap({ Int($0) }), length > 0 else { return nil }
        let sender = head.values("user-agent").first.map { String($0.prefix { $0 != "/" && $0 != " " }) }
        return state.withLock { state in
            state.count += 1
            state.works.append(Work(text: RequestText(id: state.count, date: date, sender: sender, origin: origin), length: length))
            trim(&state)
            return state.count
        }
    }

    private func trim(_ state: inout State) {
        var size = state.works.reduce(0) { $0 + $1.text.size }
        while state.works.count > (keepsText ? Self.limit : Self.traceLimit) || size > Self.sizeLimit, let place = state.works.firstIndex(where: \.text.isOver), place < state.works.count - 1 {
            size -= state.works.remove(at: place).text.size
        }
    }

    func sent(_ data: Data, _ id: Int) {
        guard keepsText else { return }
        let whole: Data? = state.withLock { state in
            guard let place = state.works.lastIndex(where: { $0.text.id == id }), state.works[place].length <= Self.bodyLimit, state.works[place].body.count < state.works[place].length else { return nil }
            state.works[place].body += data
            return state.works[place].body.count >= state.works[place].length ? state.works[place].body : nil
        }
        // Out of the lock: a long conversation takes a moment to read.
        guard let whole else { return }
        let (messages, tools) = Self.messages(in: whole)
        state.withLock { state in
            guard let place = state.works.lastIndex(where: { $0.text.id == id }) else { return }
            (state.works[place].text.messages, state.works[place].text.tools, state.works[place].body) = (messages, tools, Data())
        }
    }

    func received(_ data: Data, _ id: Int) {
        state.withLock { state in
            guard let place = state.works.lastIndex(where: { $0.text.id == id }) else { return }
            var (reply, text) = (state.works[place].reply, state.works[place].text)
            reply.take(data, into: &text)
            if !keepsText { text.forget() }
            (state.works[place].reply, state.works[place].text) = (reply, text)
        }
    }

    func end(_ id: Int) {
        state.withLock { state in
            guard let place = state.works.lastIndex(where: { $0.text.id == id }) else { return }
            var (reply, text) = (state.works[place].reply, state.works[place].text)
            reply.end(into: &text)
            if !keepsText { text.forget() }
            text.isOver = true
            (state.works[place].reply, state.works[place].text) = (ReplyReader(), text)
            state.works[place].body = Data()
            trim(&state)
        }
    }

    // MARK: What the agent sent

    static func messages(in body: Data) -> ([RequestText.Message], tools: Int) {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return ([], 0) }
        var all: [RequestText.Message] = []
        func add(_ role: String, _ content: Any?) {
            let text = Self.text(of: content)
            if !text.isEmpty { all.append(RequestText.Message(role: role, text: text)) }
        }
        // Messages, then Responses, each with its own place for the instructions.
        add("system", object["system"])
        add("system", object["instructions"])
        add("user", object["prompt"])
        if let input = object["input"] as? String { add("user", input) }
        for message in object["messages"] as? [[String: Any]] ?? object["input"] as? [[String: Any]] ?? [] {
            let role = message["role"] as? String ?? (message["type"] as? String).map { $0.hasSuffix("_output") ? "tool" : "assistant" } ?? "user"
            let parts = message["content"] as? [[String: Any]] ?? []
            // For Claude, the results of tools come from the user.
            let isResult = !parts.isEmpty && parts.allSatisfy { $0["type"] as? String == "tool_result" }
            let calls = (message["tool_calls"] as? [[String: Any]] ?? []).map(Self.call)
            let own = message["content"] == nil ? Self.text(of: [message]) : Self.text(of: message["content"])
            add(isResult ? "tool" : role, ([own] + calls).filter { !$0.isEmpty }.joined(separator: "\n\n"))
        }
        return (all, (object["tools"] as? [Any])?.count ?? 0)
    }

    private static func call(_ call: [String: Any]) -> String {
        let function = call["function"] as? [String: Any] ?? call
        return "→ \(function["name"] as? String ?? "?") \(json(function["arguments"] ?? function["input"]))"
    }

    private static func json(_ value: Any?) -> String {
        if let text = value as? String { return text }
        guard let value, JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// A text, or the parts it is made of. Images are only named.
    private static func text(of content: Any?) -> String {
        if let text = content as? String { return text }
        guard let parts = content as? [Any] else { return "" }
        return parts.compactMap { part -> String? in
            if let text = part as? String { return text }
            guard let part = part as? [String: Any] else { return nil }
            switch part["type"] as? String {
            case "tool_use", "function_call": return call(part)
            case "tool_result": return text(of: part["content"])
            case "function_call_output": return text(of: part["output"])
            case "thinking": return part["thinking"] as? String
            case "reasoning": return text(of: part["summary"])
            case let type?:
                if let text = part["text"] as? String { return text }
                return "[\(type)]"
            case nil: return part["text"] as? String
            }
        }.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}

/// Reads an answer as it comes: whole, or word by word as server-sent events, in the forms of the three APIs.
struct ReplyReader: Sendable {
    private var rest = Data()
    private var hasHead = false, isStream = false, isError = false
    /// The place in `calls` of each tool the model fills in.
    private var places: [String: Int] = [:]
    /// How many events brought words of the answer.
    private(set) var pieces = 0
    /// The server told the end: a client may leave as soon as it has it.
    private(set) var isWhole = false
    /// Past this, no answer of a model: it is no longer read.
    static let limit = 1 << 23
    private var isLost = false
    /// It came word by word and stopped before its end.
    var isCut: Bool { isStream && !isWhole && !isLost }

    mutating func take(_ data: Data, into text: inout RequestText) {
        guard !isLost else { return }
        rest += data
        defer { if rest.count > Self.limit { (rest, isLost) = (Data(), true) } }
        if !hasHead {
            guard let end = rest.range(of: HTTPHead.end) else { return }
            let head = String(decoding: rest[..<end.lowerBound], as: UTF8.self).lowercased()
            (hasHead, isStream, isError) = (true, head.contains("text/event-stream"), !head.hasPrefix("http/1.1 200"))
            rest = Data(rest[end.upperBound...])
        }
        guard isStream else { return }
        var start = rest.startIndex
        while let end = rest[start...].firstIndex(of: 10) {
            let line = rest[start..<end]
            start = end + 1
            if line.starts(with: Data("data: [DONE]".utf8)) || line.starts(with: Data("data:[DONE]".utf8)) { isWhole = true }
            guard line.starts(with: Data("data:".utf8)), let object = try? JSONSerialization.jsonObject(with: line.dropFirst(5)) as? [String: Any] else { continue }
            let before = Self.words(text)
            event(object, &text)
            if Self.words(text) > before { pieces += 1 }
        }
        rest = Data(rest[start...])
    }

    private static func words(_ text: RequestText) -> Int { text.calls.reduce(text.answer.utf8.count + text.thinking.utf8.count) { $0 + $1.text.utf8.count } }

    mutating func end(into text: inout RequestText) {
        guard hasHead, !isStream, let object = try? JSONSerialization.jsonObject(with: rest) as? [String: Any] else { return }
        (rest, isWhole) = (Data(), true)
        if isError || object["error"] is [String: Any] { text.failure = Self.failure(object) ?? text.failure; return }
        count(object["usage"], &text)
        if let choice = (object["choices"] as? [[String: Any]])?.first {
            delta(choice["message"] as? [String: Any] ?? choice, &text)
        }
        // Messages has blocks, Responses has items with blocks.
        for block in object["content"] as? [[String: Any]] ?? [] { whole(block, &text) }
        for item in object["output"] as? [[String: Any]] ?? [] {
            if item["type"] as? String == "message" { for block in item["content"] as? [[String: Any]] ?? [] { whole(block, &text) } } else { whole(item, &text) }
        }
    }

    private mutating func whole(_ block: [String: Any], _ text: inout RequestText) {
        switch block["type"] as? String {
        case "text", "output_text": text.answer += block["text"] as? String ?? ""
        case "thinking": text.thinking += block["thinking"] as? String ?? ""
        case "reasoning":
            for part in (block["content"] as? [[String: Any]] ?? []) + (block["summary"] as? [[String: Any]] ?? []) { text.thinking += part["text"] as? String ?? "" }
        case "tool_use", "function_call":
            let input = block["arguments"] as? String ?? block["input"].flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .withoutEscapingSlashes]) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
            call(String(text.calls.count), name: block["name"] as? String, input, &text)
        default: break
        }
    }

    private mutating func event(_ object: [String: Any], _ text: inout RequestText) {
        if let error = Self.failure(object) { text.failure = error; return }
        count(object["usage"] ?? (object["message"] as? [String: Any])?["usage"] ?? (object["response"] as? [String: Any])?["usage"], &text)
        if let choice = (object["choices"] as? [[String: Any]])?.first {
            if choice["finish_reason"] is String { isWhole = true }
            return delta(choice["delta"] as? [String: Any] ?? choice, &text)
        }
        if ["message_stop", "response.completed", "response.incomplete"].contains(object["type"] as? String) { isWhole = true }
        let index = (object["index"] as? NSNumber ?? object["output_index"] as? NSNumber).map { "b\($0)" } ?? ""
        switch object["type"] as? String {
        case "content_block_start":
            if let block = object["content_block"] as? [String: Any], block["type"] as? String == "tool_use" { call(index, name: block["name"] as? String, "", &text) }
        case "content_block_delta":
            guard let delta = object["delta"] as? [String: Any] else { return }
            text.answer += delta["text"] as? String ?? ""
            text.thinking += delta["thinking"] as? String ?? ""
            if let part = delta["partial_json"] as? String { call(index, name: nil, part, &text) }
        case "response.output_item.added":
            if let item = object["item"] as? [String: Any], item["type"] as? String == "function_call" { call(index, name: item["name"] as? String, "", &text) }
        case "response.output_text.delta": text.answer += object["delta"] as? String ?? ""
        case "response.reasoning_text.delta", "response.reasoning_summary_text.delta": text.thinking += object["delta"] as? String ?? ""
        case "response.function_call_arguments.delta": call(index, name: nil, object["delta"] as? String ?? "", &text)
        default: break
        }
    }

    /// A message of Chat Completions, or a piece of one.
    private mutating func delta(_ delta: [String: Any], _ text: inout RequestText) {
        text.answer += delta["content"] as? String ?? delta["text"] as? String ?? ""
        text.thinking += delta["reasoning_content"] as? String ?? delta["reasoning"] as? String ?? ""
        for (place, one) in (delta["tool_calls"] as? [[String: Any]] ?? []).enumerated() {
            let function = one["function"] as? [String: Any]
            call("c\((one["index"] as? NSNumber)?.intValue ?? place)", name: function?["name"] as? String, function?["arguments"] as? String ?? "", &text)
        }
    }

    private mutating func call(_ key: String, name: String?, _ input: String, _ text: inout RequestText) {
        let place = places[key] ?? {
            text.calls.append(RequestText.Message(role: name ?? "?", text: ""))
            places[key] = text.calls.count - 1
            return text.calls.count - 1
        }()
        let old = text.calls[place]
        text.calls[place] = RequestText.Message(role: old.role == "?" ? name ?? "?" : old.role, text: old.text + input)
    }

    /// Anthropic counts what came from the cache apart.
    private func count(_ usage: Any?, _ text: inout RequestText) {
        guard let usage = usage as? [String: Any] else { return }
        // Told by another computer: kept to what can be added up.
        func sound(_ value: Any?) -> Int64? { (value as? NSNumber).map { min(max($0.int64Value, 0), 1 << 50) } }
        func number(_ name: String) -> Int64? { sound(usage[name]) }
        if let all = number("prompt_tokens") { text.prompt = all } else if let input = number("input_tokens") {
            let new = input + (number("cache_read_input_tokens") ?? 0) + (number("cache_creation_input_tokens") ?? 0)
            text.prompt = max(new, text.prompt ?? 0)
        }
        // Claude's API tells a first figure at the start of the answer.
        if let written = number("completion_tokens") ?? number("output_tokens") { text.written = max(written, text.written ?? 0) }
        let details = (usage["prompt_tokens_details"] ?? usage["input_tokens_details"]) as? [String: Any]
        text.cached = number("cache_read_input_tokens") ?? sound(details?["cached_tokens"]) ?? text.cached
    }

    private static func failure(_ object: [String: Any]) -> String? {
        guard let error = object["error"] as? [String: Any] ?? (object["response"] as? [String: Any])?["error"] as? [String: Any] else { return nil }
        return error["message"] as? String ?? "?"
    }
}

extension RequestJournal {
    /// Finds the text of each request. The server gives its number to nobody: the time and the size of the prompt tell.
    public func texts(among all: [RequestText]) -> [Entry.ID: RequestText] {
        var found: [Entry.ID: RequestText] = [:]
        // Those whose size is known first: they leave no doubt.
        for text in all.filter({ $0.prompt != nil }) + all.filter({ $0.prompt == nil }) where text.failure == nil || text.prompt != nil {
            let near = entries.filter { entry in
                // The log gives whole seconds, and a long prompt takes a while to prepare.
                let delay = entry.start.timeIntervalSince(text.date)
                return found[entry.id] == nil && delay > -1.5 && delay < 30 && (text.prompt == nil || text.prompt == entry.prompt)
            }
            if let best = near.min(by: { abs($0.start.timeIntervalSince(text.date)) < abs($1.start.timeIntervalSince(text.date)) }) { found[best.id] = text }
        }
        return found
    }
}
