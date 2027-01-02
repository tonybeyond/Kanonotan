import Foundation

/// The models of LM Studio on another computer, as its own API tells them.
public struct StudioShelf: Hashable, Sendable {
    public struct Model: Hashable, Identifiable, Sendable {
        /// The name LM Studio knows it by.
        public let key: String
        public let title: String
        public let size: Int64
        /// The longest context it was made for, in tokens.
        public let maximum: Int?
        public let loaded: [Instance]
        public var id: String { key }
    }

    public struct Instance: Hashable, Sendable {
        public let id: String
        public let context: Int?
    }

    /// Those that answer, and not the ones that only compare texts.
    public let models: [Model]
    public var loaded: [Model] { models.filter { !$0.loaded.isEmpty } }

    init?(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let all = object["models"] as? [[String: Any]] else { return nil }
        var keys: Set<String> = []
        models = all.prefix(500).compactMap { one in
            guard one["type"] as? String == "llm", let key = one["key"] as? String, keys.insert(key).inserted else { return nil }
            let instances = (one["loaded_instances"] as? [[String: Any]] ?? []).compactMap { one in
                (one["id"] as? String).map { Instance(id: $0, context: ((one["config"] as? [String: Any])?["context_length"] as? NSNumber)?.intValue) }
            }
            return Model(key: key, title: one["display_name"] as? String ?? key, size: (one["size_bytes"] as? NSNumber)?.int64Value ?? 0,
                         maximum: (one["max_context_length"] as? NSNumber)?.intValue, loaded: instances)
        }
    }

    /// The contexts worth a choice for a model.
    public static func contexts(of model: Model) -> [Int] {
        guard let maximum = model.maximum, maximum > 0 else { return Array(all.prefix(3)) }
        let fitting = all.filter { $0 <= maximum }
        return fitting.isEmpty ? [maximum] : fitting
    }

    private static let all = [32_768, 65_536, 131_072, 262_144]
    /// Longer ones are read for minutes, and take the memory all the same.
    private static let usual = 131_072

    /// The longest that leaves some of the graphics memory free; the shortest where nobody tells what a model needs.
    public static func suited(to model: Model, _ needs: StudioNeeds?) -> Int {
        let choices = contexts(of: model), least = choices[0]
        guard let needs, let card = needs.graphics, let known = needs.models[model.key] else { return least }
        return choices.last { context in context <= max(usual, least) && known[context].map { Double($0) <= Double(card) * 0.9 } ?? false } ?? least
    }
}

/// What each model of a PC needs in its graphics memory, by its context: the estimates of LM Studio, told by the small program.
public struct StudioNeeds: Hashable, Sendable, Decodable {
    public let graphics: Int64?
    public let models: [String: [Int: Int64]]

    private enum Key: String, CodingKey { case graphics, models }

    public init(graphics: Int64?, models: [String: [Int: Int64]]) { (self.graphics, self.models) = (graphics, models) }

    public init(from decoder: any Decoder) throws {
        let all = try decoder.container(keyedBy: Key.self)
        graphics = try all.decodeIfPresent(Int64.self, forKey: .graphics).flatMap { $0 > 0 ? $0 : nil }
        models = try (all.decodeIfPresent([String: [String: Int64]].self, forKey: .models) ?? [:]).mapValues { one in
            Dictionary(one.compactMap { key, value in Int(key).flatMap { $0 > 0 && value > 0 ? ($0, value) : nil } }) { first, _ in first }
        }
    }

    /// Nil where it is not known.
    public func fits(_ model: String, _ context: Int) -> Bool? {
        guard let graphics, let need = models[model]?[context] else { return nil }
        return need <= graphics
    }
}

/// Has LM Studio load and unload. Each waits for the answer.
enum Studio {
    static func shelf(of member: Fleet.Member) -> StudioShelf? {
        Wire.get("/api/v1/models", from: member).flatMap { $0.status == 200 ? StudioShelf($0.body) : nil }
    }

    /// A large model on a slow disk takes minutes.
    static func load(_ key: String, context: Int?, on member: Fleet.Member) -> Bool {
        var body: [String: Any] = ["model": key]
        if let context { body["context_length"] = context }
        return post("/api/v1/models/load", body, member, seconds: 300)
    }

    static func unload(_ id: String, on member: Fleet.Member) -> Bool { post("/api/v1/models/unload", ["instance_id": id], member, seconds: 60) }

    private static func post(_ path: String, _ body: [String: Any], _ member: Fleet.Member, seconds: Int) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return false }
        return Wire.ask(path, data, of: member, seconds: seconds)?.status == 200
    }
}

extension Fleet {
    public enum StudioOutcome: Hashable, Sendable {
        case done
        /// It answers somebody, as far as this Mac knows.
        case working
        case unreachable
        /// What ran before runs again, if it could.
        case refused
    }

    /// Loads one in the place of those that are loaded there. The requests that come meanwhile go to the other computers.
    public func load(_ key: String, context: Int, on id: String, evenIfWorking: Bool = false) async -> StudioOutcome {
        await withCheckedContinuation { done in
            Thread.detachNewThread { [self] in done.resume(returning: change(key, context, id, evenIfWorking)) }
        }
    }

    private func change(_ key: String, _ context: Int, _ id: String, _ evenIfWorking: Bool) -> StudioOutcome {
        let gate = gate(of: id)
        gate.lock()
        defer { gate.unlock() }
        switch hold(id, evenIfWorking: evenIfWorking) {
        case .unreachable: return .unreachable
        case .working: return .working
        case .held(let member):
            defer { free(member) }
            guard let shelf = Studio.shelf(of: member) else { return .unreachable }
            guard shelf.models.contains(where: { $0.key == key }) else { return .refused }
            let before = shelf.loaded
            for one in before { for instance in one.loaded { guard Studio.unload(instance.id, on: member) else { return .refused } } }
            if Studio.load(key, context: context, on: member) { return .done }
            // Without an answer it may still be loading: to ask for more would only add to it.
            guard let now = Studio.shelf(of: member) else { return .unreachable }
            if now.loaded.contains(where: { $0.key == key }) { return .done }
            if now.loaded.isEmpty, let old = before.first { _ = Studio.load(old.key, context: old.loaded.first?.context, on: member) }
            return .refused
        }
    }

    /// Before a request goes to a model that LM Studio would load by itself, with the short context that it gives to all of them.
    /// Beside another model it is left to LM Studio: the memory may not hold both, and the other may be in use.
    func prepared(_ member: Member, _ health: NodeHealth) -> NodeHealth {
        guard health.context == nil, studio(of: member.id) != nil else { return health }
        let gate = gate(of: member.id)
        gate.lock()
        defer { gate.unlock() }
        guard let shelf = Studio.shelf(of: member), let model = shelf.models.first(where: { $0.key == health.model }) else { return health }
        if shelf.loaded.isEmpty {
            let context = member.contexts[model.key] ?? StudioShelf.suited(to: model, needs(of: member.id))
            guard Studio.load(model.key, context: context, on: member) else { return health }
        }
        let (now, problem, studio) = Self.look(member)
        guard let now else { return health }
        learn(member.id, now, problem, studio)
        return now
    }
}
