import Foundation
import Synchronization

/// Who is the one that the agents ask, and since which change: the latest one counts, whoever was away meanwhile.
public struct SwarmOrder: Codable, Hashable, Sendable {
    /// Nil while each Mac may be asked.
    public var primary: UUID?
    public var turn: Int

    public init(primary: UUID? = nil, turn: Int = 0) { (self.primary, self.turn) = (primary, turn) }

    /// Two changes made apart get the same turn: the same one of them wins everywhere.
    public func isAfter(_ other: SwarmOrder) -> Bool {
        turn != other.turn ? turn > other.turn : (primary?.uuidString ?? "") > (other.primary?.uuidString ?? "")
    }
}

/// What the Macs of a swarm ask each other, encrypted and with the secret that two of them share.
public enum SwarmMessage: Codable, Hashable, Sendable {
    /// A Mac that this one just paired with, for all of them to know each other.
    case introduce(SwarmPeer, secret: String)
    case follow(SwarmOrder)
    /// This Mac is no longer of the swarm: the one that asks, the one that is asked, or another.
    case removed(UUID)
    /// The one that asks has other addresses now.
    case moved(SwarmPeer)
    case room(SwarmModel)
    case download(SwarmModel)
    case cancel(String)
    /// What the one that is asked uses now. Since 0.18: an older one does not answer it.
    case load
    /// The models of the one that is asked, and what its server does. Since 0.19, as the next two.
    case shelf
    /// By the key its shelf gave. Without the last one, a model that answers somebody is left alone.
    /// The engine is one of those that the shelf gave, kept there for the model; nil for the one it uses by itself. Since 0.21:
    /// an older one names no engine, and would not read this word.
    /// The same goes for the context.
    case start(String, evenIfWorking: Bool, engine: Engine?, context: Int?)
    case stop(evenIfWorking: Bool)
    /// Has the one that is asked install its latest version, if its user allowed it there.
    case update
    /// What the model of the one that is asked does, request by request, without any text. Since 0.20.
    case requests
}

/// A model of the Hub, as the Mac that proposes it sees it.
public struct SwarmModel: Codable, Hashable, Sendable {
    /// As Splash names it: a repository, and its variant.
    public let id: String
    public let size: Int64
    public let shape: ModelShape?

    public init(id: String, size: Int64, shape: ModelShape?) { (self.id, self.size, self.shape) = (id, size, shape) }

    /// Nothing that a command could take for an option or a path.
    public var isSound: Bool { id.utf8.count <= 300 && !id.contains("..") && id.wholeMatch(of: /[A-Za-z0-9][\w.-]*\/[A-Za-z0-9][\w.-]*(:[A-Za-z0-9][\w.-]*)?/.asciiOnlyWordCharacters()) != nil && size > 0 }
}

/// Whether a Mac can take a model, and how far its download is.
public struct SwarmRoom: Codable, Hashable, Sendable {
    public enum Step: Codable, Hashable, Sendable {
        case absent, waiting, installed
        case running(Double?)
        case failed(String)
    }

    /// That of `MemoryFit`.
    public var verdict: String
    public var hasDisk: Bool
    public var hasSplash: Bool
    public var step: Step

    public init(verdict: MemoryFit.Verdict, hasDisk: Bool, hasSplash: Bool, step: Step) {
        (self.verdict, self.hasDisk, self.hasSplash, self.step) = (verdict.rawValue, hasDisk, hasSplash, step)
    }

    public var fit: MemoryFit.Verdict { MemoryFit.Verdict(rawValue: verdict) ?? .unknown }
    /// Whether the download can begin there.
    public var canStart: Bool {
        switch step {
        case .absent, .failed: hasSplash && hasDisk && [.comfortable, .tight].contains(fit)
        default: false
        }
    }
}

/// The models that a Mac can start, and what its server does.
public struct SwarmShelf: Codable, Hashable, Sendable {
    /// An engine that can run a model there, and whether the model then fits.
    public struct Way: Codable, Hashable, Sendable {
        /// Kept as it came: a later version may know others.
        private let name: String
        private let verdict: String
        /// The one to run an agent with, in tokens. Nil where the engine chooses it.
        public let context: Int?
        private let isRoomy: Bool?

        public init(_ engine: Engine, verdict: MemoryFit.Verdict, context: Int? = nil, suitsAgents: Bool = false) {
            (name, self.verdict, self.context, isRoomy) = (engine.rawValue, verdict.rawValue, context, suitsAgents)
        }

        /// Whether an agent can work there, and the model fits with ease.
        public var suitsAgents: Bool { isRoomy == true }

        public var engine: Engine? { Engine(rawValue: name) }
        public var fit: MemoryFit.Verdict { MemoryFit.Verdict(rawValue: verdict) ?? .unknown }
    }

    public struct Model: Codable, Hashable, Sendable {
        /// What that Mac finds it by. It says nothing here.
        public let key: String
        public let title: String
        public let size: Int64
        /// That of `MemoryFit`.
        public let verdict: String

        /// The one it starts with by itself comes first. Since 0.21.
        private let ways: [Way]?
        /// Tokens read a second, measured there or not. Since 0.21.
        private let reading: Double?
        private let isMeasured: Bool?
        /// Nil where its tool calls were not tested.
        public let isReliable: Bool?

        public init(key: String, title: String, size: Int64, verdict: MemoryFit.Verdict, ways: [Way]? = nil, wait: AgentWait? = nil, isReliable: Bool? = nil) {
            (self.key, self.title, self.size, self.verdict, self.ways) = (key, title, size, verdict.rawValue, ways)
            (reading, isMeasured, self.isReliable) = (wait?.tokensPerSecond, wait?.isMeasured, isReliable)
        }

        public var wait: AgentWait? { reading.flatMap { AgentWait(told: $0, isMeasured: isMeasured == true) } }

        public var fit: MemoryFit.Verdict { MemoryFit.Verdict(rawValue: verdict) ?? .unknown }
        /// Those that this version knows too.
        public var engines: [Way] { (ways ?? []).filter { $0.engine != nil } }
    }

    public enum Step: Codable, Hashable, Sendable {
        case stopped, ready, stopping
        case starting(Double?)
        case failed(String)
    }

    public var models: [Model]
    public var step: Step
    /// The model that is served, as the user reads it.
    public var title: String?
    public var key: String?
    /// That of the model that is served. Since 0.21.
    private var engineName: String?
    /// As set for that model. Nil where its engine chose it.
    public var context: Int?
    public var update: SwarmUpdate

    public init(models: [Model], step: Step, title: String? = nil, key: String? = nil, engine: Engine? = nil, context: Int? = nil, update: SwarmUpdate) {
        (self.models, self.step, self.title, self.key, engineName, self.context, self.update) = (models, step, title, key, engine?.rawValue, context, update)
    }

    public var engine: Engine? { engineName.flatMap(Engine.init) }

    public var isRunning: Bool { switch step { case .ready, .stopping, .starting: true; case .stopped, .failed: false } }
    public var isMoving: Bool { switch step { case .stopping, .starting: true; default: false } }
}

/// The version of Kanonotan on a Mac, and whether another one can have it updated.
public struct SwarmUpdate: Codable, Hashable, Sendable {
    public enum Step: Codable, Hashable, Sendable {
        /// `waiting` is for the answers under way, and `gaveUp` when they did not end.
        case idle, checking, waiting, installing, upToDate, gaveUp
        case downloading(Double?)
        case failed(String)
    }

    /// As the user reads it, and the number that grows with each one.
    public var version: String
    public var build: Int
    /// The user of that Mac allowed it.
    public var isAllowed: Bool
    /// One built from source has nowhere to take an update from.
    public var hasFeed: Bool
    public var step: Step

    public init(version: String, build: Int, isAllowed: Bool, hasFeed: Bool, step: Step = .idle) {
        (self.version, self.build, self.isAllowed, self.hasFeed, self.step) = (version, build, isAllowed, hasFeed, step)
    }

    public var isMoving: Bool { switch step { case .checking, .waiting, .installing, .downloading: true; default: false } }
}

/// Why a Mac does not do what another one asked for.
public enum SwarmObstacle: String, Codable, Hashable, Sendable {
    /// Its model answers somebody.
    case working
    /// A test, a comparison or another change is under way.
    case busy
    /// It no longer has the model, or nothing to run it.
    case gone
    case tooLarge
    /// Its user did not allow updates from another Mac.
    case notAllowed
    case noFeed
}

public enum SwarmReply: Codable, Hashable, Sendable {
    case done
    case order(SwarmOrder)
    case room(SwarmRoom)
    /// And whether its model works now.
    case load(MacLoad, isWorking: Bool)
    case shelf(SwarmShelf)
    case requests(RequestDigest)
    case hindered(SwarmObstacle)
    case refused(String)
}

/// Who may come from the network: the Macs of the swarm, each with its secret, beside the guests with the key of this Mac.
public final class SwarmGate: Sendable {
    public typealias Answer = @Sendable (UUID, SwarmMessage) async -> SwarmReply

    private struct State {
        var secrets: [UUID: String] = [:]
        /// The one Mac that may ask this one, and what the others are told.
        var primary: UUID?
        var refusal: String?
    }

    static let path = "/kanonotan/swarm", bodyLimit = 1 << 20
    private let state = Mutex(State())
    private let answer: Answer

    public init(answer: @escaping Answer) { self.answer = answer }

    public func set(_ secrets: [UUID: String]) { state.withLock { $0.secrets = secrets } }

    /// With a primary, nobody else gets an answer of the model of this Mac.
    public func only(_ primary: UUID?, refusal: String?) { state.withLock { ($0.primary, $0.refusal) = (primary, refusal) } }

    func member(_ head: HTTPHead) -> UUID? {
        // All are looked at, whichever is right.
        state.withLock { state in
            var found: UUID?
            for (id, secret) in state.secrets where head.hasKey(secret) { found = id }
            return found
        }
    }

    /// Why a request for the model is refused; nil if it is not.
    func refusal(of member: UUID?) -> String? { state.withLock { $0.primary == nil || $0.primary == member ? nil : $0.refusal ?? "this Mac only answers another one" } }

    func reply(to body: Data, of member: UUID) -> Data? {
        guard let message = try? JSONDecoder().decode(SwarmMessage.self, from: body) else { return nil }
        return try? JSONEncoder().encode(Blocking.run { [answer] in await answer(member, message) })
    }
}

public enum Swarm {
    public enum Failure: Error, Hashable, Sendable {
        case unreachable
        /// It no longer knows this Mac.
        case stranger
        /// It answers, but does not know this message: an older one.
        case foreign
    }

    /// The secret of a pair goes encrypted only.
    public static func send(_ message: SwarmMessage, to node: Node, secret: String, seconds: Int = 15) async throws -> SwarmReply {
        guard node.certificate != nil else { throw Failure.unreachable }
        let body = try JSONEncoder().encode(message), member = Fleet.Member(node, key: secret)
        let got = await withCheckedContinuation { done in
            Thread.detachNewThread { done.resume(returning: Wire.ask(SwarmGate.path, body, of: member, seconds: seconds)) }
        }
        guard let got else { throw Failure.unreachable }
        if got.status == 401 { throw Failure.stranger }
        if got.status == 400 { throw Failure.foreign }
        guard got.status == 200, let reply = try? JSONDecoder().decode(SwarmReply.self, from: got.body) else { throw Failure.unreachable }
        return reply
    }

    public static func newSecret() throws -> String { try Pairing.newSecret() }

    /// The address where a Mac answers, among those it gave: two Macs can share one network and not the others.
    public static func reach(_ peer: SwarmPeer, secret: String, first: String?) async -> String? {
        var places = first.map { [$0] } ?? []
        for place in peer.addresses where !places.contains(place) { places.append(place) }
        return await withTaskGroup(of: (Int, Bool).self) { group in
            for (rank, place) in places.enumerated() {
                let member = Fleet.Member(Node(name: peer.name, host: place, port: peer.port, certificate: peer.certificate), key: secret)
                group.addTask { await withCheckedContinuation { done in Thread.detachNewThread { done.resume(returning: (rank, Wire.get("/v1/models", from: member) != nil)) } } }
            }
            var good: [Int] = []
            for await (rank, isGood) in group where isGood { good.append(rank) }
            return good.min().map { places[$0] }
        }
    }
}
