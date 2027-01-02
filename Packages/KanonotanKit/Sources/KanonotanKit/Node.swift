import Foundation

/// Another computer that answers requests: one with Kanonotan, or any server with the API of OpenAI, such as LM Studio on a PC.
public struct Node: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    public var name: String
    /// An address or a name, without the port.
    public var host: String
    public var port: Int
    /// The authority to trust, for a Kanonotan that encrypts. Without it, nothing is encrypted.
    public var certificate: String?
    /// Nil for the one that is loaded there.
    public var model: String?
    public var isOn = true
    /// It only takes the requests that name it.
    public var isByName: Bool?
    /// A Mac that was paired with this one, and not an address that was typed.
    public var isPaired: Bool?
    /// The other addresses such a Mac gave.
    public var others: [String]?
    /// A PC where the small program that comes with the app tells the load.
    public var tellsLoad: Bool?
    /// The contexts that the user chose for the models of LM Studio there, in tokens. The others get one that suits them.
    public var contexts: [String: Int]?
    public static let loadPort = 8012

    public init(name: String, host: String, port: Int, certificate: String? = nil, model: String? = nil) {
        (self.name, self.host, self.port, self.certificate, self.model) = (name, host, port, certificate, model)
    }

    /// What it uses now. Nil where that program does not answer.
    public func load() async -> MacLoad? { await Self.load(of: program) }

    /// What the models of LM Studio need there. Nil where that program does not tell, or does not know yet.
    public func needs() async -> StudioNeeds? {
        await Self.ask("/contexts", of: program)
    }

    /// Nothing secret goes there, nor comes from there.
    private var program: Fleet.Member {
        var place = self
        (place.port, place.certificate) = (Self.loadPort, nil)
        return Fleet.Member(place, key: nil)
    }

    static func load(of member: Fleet.Member) async -> MacLoad? { await ask("/load", of: member) }

    private static func ask<Answer: Decodable & Sendable>(_ path: String, of member: Fleet.Member) async -> Answer? {
        await withCheckedContinuation { done in
            Thread.detachNewThread {
                let answer = Wire.get(path, from: member)
                done.resume(returning: answer.flatMap { $0.status == 200 ? try? JSONDecoder().decode(Answer.self, from: $0.body) : nil })
            }
        }
    }

    /// Whether `certificate` can be one.
    public static func isCertificate(_ text: String) -> Bool { Wire.isAuthority(text) }

    /// Reads `100.90.1.2:1235`, `http://pc.local:1234/v1` and the like. Nil for anything else.
    public static func place(in text: String) -> (host: String, port: Int?, isSecure: Bool)? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let parts = URLComponents(string: text.contains("://") ? text : "http://" + text), ["http", "https"].contains(parts.scheme?.lowercased()),
              parts.user == nil, let host = parts.host, !host.isEmpty, host.wholeMatch(of: /[A-Za-z0-9._-]+/) != nil, parts.port.map({ (1...65_535).contains($0) }) ?? true else { return nil }
        return (host, parts.port, parts.scheme?.lowercased() == "https")
    }
}

/// What a computer can take, as it tells.
public struct NodeHealth: Hashable, Sendable {
    /// The name to ask for.
    public var model: String
    /// In tokens; nil where the server does not tell.
    public var context: Int?
    /// How many requests it works on at once.
    public var slots: Int
    /// Whether those requests share the context.
    public var sharesContext: Bool

    /// The model itself, where `model` is a name that all of them answer to.
    public var title: String?

    public init(model: String, context: Int?, slots: Int = 1, sharesContext: Bool = false, title: String? = nil) {
        (self.model, self.context, self.slots, self.sharesContext, self.title) = (model, context, slots, sharesContext, title)
    }

    /// From `/v1/models`, for a Kanonotan: the name every model answers to is its own.
    static func kanonotan(_ data: Data) -> NodeHealth? {
        guard let all = models(data), let own = all.first(where: { $0["id"] as? String == ServeSettings.clientName }) else { return nil }
        let meta = own["meta"] as? [String: Any]
        let title = all.lazy.compactMap { $0["id"] as? String }.first { $0 != ServeSettings.clientName && !$0.hasPrefix(ServeSettings.clientName + "/") }
        return NodeHealth(model: ServeSettings.clientName, context: (own["context_length"] as? NSNumber ?? meta?["n_ctx"] as? NSNumber)?.intValue, title: title)
    }

    /// From `/api/v1/models` of LM Studio.
    static func studio(_ data: Data, wanted: String?) -> NodeHealth? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let all = object["models"] as? [[String: Any]] else { return nil }
        let models = all.filter { $0["type"] as? String == "llm" }
        for model in models {
            for one in model["loaded_instances"] as? [[String: Any]] ?? [] {
                guard let id = one["id"] as? String, wanted == nil || wanted == id || wanted == model["key"] as? String else { continue }
                let config = one["config"] as? [String: Any]
                return NodeHealth(model: id, context: (config?["context_length"] as? NSNumber)?.intValue, slots: max(1, (config?["parallel"] as? NSNumber)?.intValue ?? 1), sharesContext: true)
            }
        }
        // It loads the one that is asked for.
        return wanted.flatMap { wanted in models.contains { $0["key"] as? String == wanted } ? NodeHealth(model: wanted, context: nil) : nil }
    }

    /// From `/v1/models` of any other server.
    static func other(_ data: Data, wanted: String?) -> NodeHealth? {
        let all = (models(data) ?? []).filter { $0["id"] is String }
        guard let one = wanted == nil ? all.first : all.first(where: { $0["id"] as? String == wanted }), let name = one["id"] as? String else { return nil }
        // llama.cpp tells it in the first place, vLLM in the last.
        let context = (one["meta"] as? [String: Any])?["n_ctx"] as? NSNumber ?? one["context_length"] as? NSNumber ?? one["max_model_len"] as? NSNumber
        return NodeHealth(model: name, context: context.map(\.intValue).flatMap { $0 > 0 ? $0 : nil })
    }

    private static func models(_ data: Data) -> [[String: Any]]? { (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] as? [[String: Any]] }
}
