import Foundation

/// The computers of the user and what each can do now, for an agent to read.
public struct SwarmStatus: Codable, Hashable, Sendable {
    public enum State: String, Codable, Sendable { case ready, noModel = "no_model", unreachable, refusedKey = "refused_key", off }

    /// A model that the computer holds and does not run.
    public struct Model: Codable, Hashable, Sendable {
        public let model: String
        public let sizeGb: Double
        /// That of `MemoryFit`.
        public let fits: String

        public init(_ model: SwarmShelf.Model) { (self.model, sizeGb, fits) = (model.title, SwarmStatus.gigabytes(model.size), model.fit.rawValue) }
    }

    public struct Computer: Codable, Hashable, Sendable {
        /// What to ask for to reach this one alone.
        public let name: String
        public let isThisMac: Bool
        public let state: State
        public let model: String?
        public let contextTokens: Int?
        public let requestsAtOnce: Int?
        public let requestsRunning: Int
        public let readsTokensPerSecond, writesTokensPerSecond: Int?
        /// Loaded by something else than its model: the others are asked first.
        public let isBusyElsewhere: Bool
        /// Never chosen for a request that does not name it. Nil for the others.
        public let isOnlyByName: Bool?
        public let memoryGb, memoryFreeGb: Double?
        public let processorPercent, graphicsPercent: Int?
        /// Nil where the computer does not tell.
        public let otherModels: [Model]?

        public init(name: String, isThisMac: Bool, state: State, health: NodeHealth?, pace: Pace? = nil, load: MacLoad? = nil, running: Int = 0, isStrained: Bool = false, isByName: Bool = false, shelf: SwarmShelf? = nil) {
            isOnlyByName = isByName ? true : nil
            (self.name, self.isThisMac, self.state, requestsRunning, isBusyElsewhere) = (name, isThisMac, state, running, isStrained)
            (model, contextTokens, requestsAtOnce) = (health.map { $0.title ?? $0.model }, health?.context, health?.slots)
            (readsTokensPerSecond, writesTokensPerSecond) = (pace.flatMap { Self.rate($0.read) }, pace.flatMap { Self.rate($0.write) })
            (memoryGb, memoryFreeGb) = (load.map { Self.memory($0.memory) }, load.map { Self.memory($0.available) })
            (processorPercent, graphicsPercent) = (load?.processor.flatMap(Self.percent), load?.graphics.flatMap(Self.percent))
            otherModels = shelf.map { shelf in shelf.models.filter { !(shelf.isRunning && $0.key == shelf.key) }.map(Model.init) }
        }

        /// Counted as the makers of computers do, and as the app shows it: 36 for a Mac of 36 GB.
        private static func memory(_ bytes: Int64) -> Double { (Double(bytes) / 1_073_741_824 * 10).rounded() / 10 }
        private static func rate(_ seconds: Double) -> Int? { seconds > 0 ? Int(exactly: (1 / seconds).rounded()) : nil }
        private static func percent(_ share: Double) -> Int? { share.isFinite ? Int((min(max(share, 0), 1) * 100).rounded()) : nil }
    }

    /// Whether `kanonotan` chooses among them. Else it is this Mac.
    public let isShared: Bool
    public let computers: [Computer]

    public init(isShared: Bool, computers: [Computer]) { (self.isShared, self.computers) = (isShared, computers) }

    static func gigabytes(_ bytes: Int64) -> Double { (Double(bytes) / 1e8).rounded() / 10 }

    func json() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }
}
