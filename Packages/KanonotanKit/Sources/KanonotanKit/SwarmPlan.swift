import Foundation

/// What each Mac of a swarm could run so that one of them holds the best model and the others answer quickly.
///
/// It only proposes, from what each Mac tells of its own models. Nobody knows here how good a model is: its size stands for
/// it, unless its tool calls were tested and failed.
public struct SwarmPlan: Hashable, Sendable {
    public enum Part: Hashable, Sendable {
        /// For what is hard, asked by the name of its computer.
        case big
        case quick
        /// Nothing there is quick: the quickest it has.
        case quickest
    }

    public struct Pick: Hashable, Sendable {
        public var model: SwarmShelf.Model
        public var way: SwarmShelf.Way
        public var part: Part

        public init(_ model: SwarmShelf.Model, _ way: SwarmShelf.Way, _ part: Part) { (self.model, self.way, self.part) = (model, way, part) }

        /// Whether the Mac does it already.
        public func isDone(on shelf: SwarmShelf) -> Bool {
            shelf.isRunning && shelf.key == model.key && shelf.engine == way.engine && (way.context == nil || shelf.context == way.context)
        }
    }

    /// By Mac. One without any model that suits has none.
    public let picks: [UUID: Pick]

    public init(_ shelves: [UUID: SwarmShelf]) {
        let pool = shelves.mapValues(Self.suited)
        // The same swarm gets the same proposal each time.
        let all = pool.sorted { $0.key.uuidString < $1.key.uuidString }.flatMap { id, some in some.map { (id: id, one: $0) } }
        guard let big = Self.largest(all, \.one) else { picks = [:]; return }
        var picks = [big.id: Pick(big.one.model, big.one.way, .big)]
        for (id, some) in pool where id != big.id {
            if let one = Self.largest(some.filter { $0.model.wait?.level == .fast }, \.self) { picks[id] = Pick(one.model, one.way, .quick) }
            else if let one = some.max(by: { $0.speed < $1.speed }) { picks[id] = Pick(one.model, one.way, .quickest) }
        }
        self.picks = picks
    }

    private struct Candidate {
        let model: SwarmShelf.Model, way: SwarmShelf.Way
        var speed: Double { model.wait?.tokensPerSecond ?? 0 }
        /// Below, the start of a Claude Code session leaves little for the work itself.
        var isAmple: Bool { way.context ?? .max >= 65_536 }
    }

    /// Those with room for an agent. One with little room, or that fails the calls of tools, only serves where there is no other.
    private static func suited(_ shelf: SwarmShelf) -> [Candidate] {
        let all = shelf.models.compactMap { model in model.engines.first(where: \.suitsAgents).map { Candidate(model: model, way: $0) } }
        let ample = all.filter(\.isAmple), roomy = ample.isEmpty ? all : ample
        let sound = roomy.filter { $0.model.isReliable != false }
        return sound.isEmpty ? roomy : sound
    }

    /// Of those about as large, the quickest.
    private static func largest<T>(_ all: [T], _ one: (T) -> Candidate) -> T? {
        guard let most = all.map({ one($0).model.size }).max() else { return nil }
        return all.filter { Double(one($0).model.size) >= Double(most) * 0.9 }.max { one($0).speed < one($1).speed }
    }

    /// The smallest context in which an agent can work: it sends up to 26,500 tokens before the first question.
    public static let least = 32_768

    /// The context in use where it is comfortable and enough for an agent, else the largest of the usual ones that is.
    public static func context(now: Int, maximum: Int?, isComfortable: (Int) -> Bool) -> Int? {
        let now = min(now, maximum ?? .max)
        if now >= least, isComfortable(now) { return now }
        return [131_072, 65_536, least].first { (now < least || $0 < now) && $0 <= maximum ?? .max && isComfortable($0) }
    }
}
