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
            shelf.isRunning && shelf.step != .stopping && shelf.key == model.key && shelf.engine == way.engine && (way.context == nil || shelf.context == way.context)
        }
    }

    /// By Mac. One without any model that suits has none.
    public let picks: [UUID: Pick]

    public init(_ shelves: [UUID: SwarmShelf]) {
        // The same swarm gets the same proposal each time.
        let pool = shelves.sorted { $0.key.uuidString < $1.key.uuidString }.map { ($0.key, Self.candidates($0.key, $0.value)) }
        guard let big = Self.largest(Self.suited(pool.flatMap(\.1))) else { picks = [:]; return }
        var picks = [big.id: Pick(big.model, big.way, .big)]
        for (id, all) in pool where id != big.id {
            let some = Self.suited(all)
            if let one = Self.largest(some.filter { $0.model.wait?.level == .fast }) { picks[id] = Pick(one.model, one.way, .quick) }
            // Where nobody knows how fast they are, the smallest.
            else if let one = some.max(by: { ($0.speed, -$0.model.size) < ($1.speed, -$1.model.size) }) { picks[id] = Pick(one.model, one.way, .quickest) }
        }
        self.picks = picks
    }

    private struct Candidate {
        let id: UUID, model: SwarmShelf.Model, way: SwarmShelf.Way
        var speed: Double { model.wait?.tokensPerSecond ?? 0 }
        var isAmple: Bool { SwarmPlan.isAmple(way) }
    }

    /// Below, the start of a Claude Code session leaves little for the work itself.
    private static func isAmple(_ way: SwarmShelf.Way) -> Bool { way.context ?? .max >= 65_536 }

    /// Each model with the engine that it uses by itself, unless only the other one leaves it enough room.
    private static func candidates(_ id: UUID, _ shelf: SwarmShelf) -> [Candidate] {
        shelf.models.compactMap { model in
            let ways = model.engines.filter(\.suitsAgents)
            return (ways.first(where: isAmple) ?? ways.first).map { Candidate(id: id, model: model, way: $0) }
        }
    }

    /// One that fails the calls of tools only serves where there is no other; then one with little room.
    private static func suited(_ all: [Candidate]) -> [Candidate] {
        let reliable = all.filter { $0.model.isReliable != false }, sound = reliable.isEmpty ? all : reliable
        let ample = sound.filter(\.isAmple)
        return ample.isEmpty ? sound : ample
    }

    /// Of those about as large, the quickest.
    private static func largest(_ all: [Candidate]) -> Candidate? {
        guard let most = all.map(\.model.size).max() else { return nil }
        return all.filter { Double($0.model.size) >= Double(most) * 0.9 }.max { ($0.speed, $0.model.size) < ($1.speed, $1.model.size) }
    }

    /// The smallest context in which an agent can work: it sends up to 26,500 tokens before the first question.
    public static let least = 32_768

    /// The context in use where it is comfortable and enough for an agent, else the largest of the usual ones that is.
    public static func context(now: Int, maximum: Int?, isComfortable: (Int) -> Bool) -> Int? {
        let now = min(now, maximum ?? .max)
        if now >= least, isComfortable(now) { return now }
        return [131_072, 65_536, least].first { (now < least || $0 < now) && $0 <= maximum ?? .max && isComfortable($0) }
    }

    /// The context that a model starts with. Nil where nobody chose it, the engine does (`isOpen`), and the model goes further than the usual one.
    public static func start(chosen: Int?, usual: Int, maximum: Int?, isOpen: Bool) -> Int? {
        if chosen == nil, isOpen, maximum ?? .max > usual { return nil }
        return min(chosen ?? usual, maximum ?? .max)
    }

    /// What to ask for a model whose user set the context `chosen`, or left it to the engine, which then takes the `usual` one. Left
    /// to it, it stays so where that one is comfortable: the context is then nil.
    public static func advice(chosen: Int?, usual: Int, maximum: Int?, isComfortable: (Int) -> Bool) -> (context: Int?, suitsAgents: Bool) {
        let advised = context(now: chosen ?? usual, maximum: maximum, isComfortable: isComfortable)
        return (chosen == nil && advised == usual ? nil : advised, advised != nil)
    }
}
