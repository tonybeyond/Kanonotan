import Foundation
import Synchronization

/// The computers that share the requests, and which of them gets the next one.
///
/// A request goes where it should end first, by the measured pace of each computer, what waits there, and what it has read
/// already of the conversation. Until they are measured, and where two are about as fast, the order of the user decides.
/// Models are never split.
public final class Fleet: Sendable {
    /// One of them, with all it takes to ask it.
    public struct Member: Identifiable, Hashable, Sendable {
        /// The name of this Mac among them.
        public static let here = "here"

        public let id: String
        let host: String
        let port: Int
        let key: String?
        let certificate: String?
        let wanted: String?
        let contexts: [String: Int]

        /// The model that runs on this Mac.
        public init(port: Int) { (id, host, self.port, key, certificate, wanted, contexts) = (Self.here, "127.0.0.1", port, nil, nil, nil, [:]) }

        public init(_ node: Node, key: String?) {
            (id, host, port, self.key, certificate, wanted) = (node.id.uuidString, node.host, node.port, key, node.certificate, node.model)
            contexts = node.contexts ?? [:]
        }

        var isHere: Bool { id == Self.here }
    }

    public enum Problem: Hashable, Sendable {
        case unreachable, refusedKey, noModel
    }

    /// What the app shows of one.
    public struct Report: Hashable, Sendable {
        public internal(set) var health: NodeHealth?
        public internal(set) var problem: Problem?
        public internal(set) var running = 0
        /// Requests answered since the address opened.
        public internal(set) var served = 0
        /// Requests it left to another one.
        public internal(set) var missed = 0
        /// Of the requests that run.
        var tokens = 0
        /// Of the model that runs there now.
        public var pace: Pace? { measured.flatMap { $0.health == health ? $0.pace : nil } }
        /// It could be measured, and is not. One that hides its context never is.
        public var isUnmeasured: Bool { pace == nil && health?.context != nil }
        var measured: Measured?
        public internal(set) var isMeasuring = false
        /// Since it last answered with this model.
        var attempts = 0
        /// When it was last asked for its pace, and when it last answered a request.
        var measuredAt: ContinuousClock.Instant?
        var servedAt: ContinuousClock.Instant?
        /// What the computer uses now, for a Mac that tells it.
        public internal(set) var load: MacLoad?
        /// Its models, where LM Studio answers.
        public internal(set) var studio: StudioShelf?
        /// What they need there. Nil where nobody tells.
        public internal(set) var needs: StudioNeeds?
        /// LM Studio loads another model there, as the user asked.
        public internal(set) var isLoading = false
        /// How much slower it is for now because of something else. What lasts one reading only does not count.
        var slowdown = 1.0
        var lastSlowdown = 1.0
        /// So loaded that the others are better asked first.
        public var isStrained: Bool { Self.strains(slowdown) }
        /// Seen so loaded once: the next reading tells whether it lasts.
        var mayBeStrained: Bool { !isStrained && Self.strains(lastSlowdown) }
        private static func strains(_ slowdown: Double) -> Bool { slowdown >= 2.5 }

        /// Not known yet, or known for long by a computer in use: it may have been busy with something else that day.
        /// One that nobody uses is left alone, or its model would never leave the memory.
        func needsMeasure(at now: ContinuousClock.Instant) -> Bool {
            // Out of memory for a time, it may do better later.
            if pace == nil { return attempts < 3 || measuredAt.map { now - $0 > .seconds(1_800) } ?? true }
            guard let measuredAt, let servedAt else { return false }
            return now - measuredAt > .seconds(1_800) && now - servedAt < .seconds(180)
        }
    }

    struct Measured: Hashable, Sendable {
        let health: NodeHealth
        let pace: Pace
    }

    /// Who gets a conversation that nobody has read yet. One that was read stays where it was, or all of it is read again.
    public enum Rule: String, CaseIterable, Identifiable, Sendable {
        /// The one that should answer first.
        case fastest
        /// The first of the list that has room.
        case order
        /// Each in turn.
        case turns
        public var id: String { rawValue }
    }

    private struct State {
        var members: [Member] = []
        var rule = Rule.fastest
        /// What agents call each one, to ask for it alone.
        var names: [String: String] = [:]
        /// Those that only take the requests that name them.
        var reserved: Set<String> = []
        /// When each last got a new conversation.
        var given: [String: Int] = [:]
        var reports: [String: Report] = [:]
        /// Where each conversation began, and when it was last seen.
        var homes: [Int: (member: String, turn: Int)] = [:]
        var turn = 0
        /// One change at a time at each computer.
        var gates: [String: Gate] = [:]
    }

    final class Gate: Sendable {
        private let isOpen = DispatchSemaphore(value: 1)
        func lock() { isOpen.wait() }
        func unlock() { isOpen.signal() }
    }

    func gate(of id: String) -> Gate {
        state.withLock { state in
            if let gate = state.gates[id] { return gate }
            let gate = Gate()
            state.gates[id] = gate
            return gate
        }
    }

    func studio(of id: String) -> StudioShelf? { state.withLock { $0.reports[id]?.studio } }
    func needs(of id: String) -> StudioNeeds? { state.withLock { $0.reports[id]?.needs } }

    enum Hold { case held(Member), working, unreachable }

    /// Once held, nothing more goes there until `free`.
    func hold(_ id: String, evenIfWorking: Bool) -> Hold {
        state.withLock { state in
            guard let member = state.members.first(where: { $0.id == id }), let report = state.reports[id], report.studio != nil else { return .unreachable }
            guard evenIfWorking || report.running == 0 else { return .working }
            state.reports[id]?.isLoading = true
            state.reports[id]?.health = nil
            return .held(member)
        }
    }

    func free(_ member: Member) {
        let (health, problem, studio) = Self.look(member)
        state.withLock { $0.reports[member.id]?.isLoading = false }
        guard state.withLock({ $0.members.contains(member) }) else { return }
        learn(member.id, health, problem, studio)
    }

    static let homeLimit = 2_000
    private let state = Mutex(State())
    public let log = FleetLog()

    public init() {}

    public var reports: [String: Report] { state.withLock { $0.reports } }

    /// In the order the user wants them used.
    public func set(_ members: [Member]) {
        state.withLock { state in
            for member in members where state.members.first(where: { $0.id == member.id }) != member {
                // Another address or key: what was known no longer holds, but its requests still run.
                (state.reports[member.id, default: Report()].health, state.reports[member.id, default: Report()].problem) = (nil, nil)
                // This Mac only changes its port.
                if !member.isHere { (state.reports[member.id, default: Report()].measured, state.reports[member.id, default: Report()].attempts) = (nil, 0) }
            }
            state.members = members
            let known = Set(members.map(\.id))
            state.reports = state.reports.filter { known.contains($0.key) }
            state.homes = state.homes.filter { known.contains($0.value.member) }
        }
    }

    public func follow(_ rule: Rule) { state.withLock { $0.rule = rule } }

    /// Keeps these for the agents that name them.
    public func reserve(_ ids: Set<String>) { state.withLock { $0.reserved = ids } }

    /// Names them for the agents, as `kanonotan/office-pc`; they stay the same as long as the list does.
    public func name(_ all: [(id: String, name: String)]) {
        state.withLock { state in
            state.names = [:]
            for one in all { state.names[one.id] = Self.name(one.name, beside: Set(state.names.values)) }
        }
    }

    static func name(_ text: String, beside others: Set<String>) -> String {
        let plain = text.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US")).replacing(/[^a-z0-9]+/, with: "-")
        let word = plain.trimmingCharacters(in: ["-"]), base = ServeSettings.clientName + "/" + (word.isEmpty ? "computer" : word)
        return ([base] + (2...).lazy.prefix(others.count + 1).map { "\(base)-\($0)" }).first { !others.contains($0) } ?? base
    }

    public var names: [String: String] { state.withLock { $0.names } }

    /// Those that answer, by the names agents may ask for.
    public var open: [(name: String, context: Int?)] {
        state.withLock { state in state.members.compactMap { member in state.names[member.id].flatMap { name in state.reports[member.id]?.health.map { (name, $0.context) } } } }
    }

    enum Wish: Equatable { case any, one(String), unknown }

    /// What the name of a model asks for. Any other than those of the fleet is for all of them, as with one computer.
    func wish(_ model: String?) -> Wish {
        guard let model = model?.lowercased(), model.hasPrefix(ServeSettings.clientName + "/") else { return .any }
        return state.withLock { state in
            state.members.first { state.names[$0.id] == model }.map { .one($0.id) } ?? .unknown
        }
    }

    /// The app knows its own model without asking.
    public func setHere(_ health: NodeHealth?) { learn(Member.here, health, health == nil ? .noModel : nil) }

    func learn(_ id: String, _ health: NodeHealth?, _ problem: Problem?, _ studio: StudioShelf? = nil) {
        state.withLock { state in
            guard state.members.contains(where: { $0.id == id }) else { return }
            var report = state.reports[id] ?? Report()
            // Between two models, what it tells holds for a moment only.
            guard !report.isLoading else { return }
            report.studio = studio
            if report.health != health { report.attempts = 0 }
            (report.health, report.problem) = (health, problem)
            state.reports[id] = report
        }
    }

    func learn(_ id: String, _ pace: Pace) {
        state.withLock { state in if let health = state.reports[id]?.health { state.reports[id]?.measured = Measured(health: health, pace: pace) } }
    }

    /// Nil where it did not tell.
    public func learn(_ id: String, load: MacLoad?, isWorking: Bool = false) {
        state.withLock { state in
            guard var report = state.reports[id] else { return }
            let now = load?.slowdown(isWorking: isWorking || report.running > 0 || report.isMeasuring) ?? 1
            (report.load, report.slowdown, report.lastSlowdown) = (load, min(now, report.lastSlowdown), now)
            state.reports[id] = report
        }
    }

    public func learn(_ id: String, needs: StudioNeeds?) { state.withLock { $0.reports[id]?.needs = needs } }

    /// Whether to read the loads again soon: one computer has just become busy, or only seems so.
    public var wantsLoadSoon: Bool { state.withLock { $0.reports.values.contains(where: \.mayBeStrained) } }

    /// Measures those that need it and have nothing to do. Alone, a computer has no need of it.
    func measure(at now: ContinuousClock.Instant = .now) {
        let idle = state.withLock { state -> [(Member, NodeHealth, Int)] in
            guard state.members.count > 1 else { return [] }
            return state.members.compactMap { member in
                // A server that does not tell its context may have to load the model first.
                guard let report = state.reports[member.id], let health = report.health, health.context != nil,
                      report.needsMeasure(at: now), !report.isMeasuring, report.running == 0,
                      // Measured while it is loaded, it would seem slow long after.
                      report.pace == nil || report.slowdown < 1.5 else { return nil }
                state.reports[member.id]?.isMeasuring = true
                state.reports[member.id]?.attempts += 1
                state.reports[member.id]?.measuredAt = now
                return (member, health, report.served)
            }
        }
        for (member, health, served) in idle {
            Thread.detachNewThread { [self] in
                let pace = Pace.measure(member, health)
                state.withLock { state in
                    guard let report = state.reports[member.id] else { return }
                    state.reports[member.id]?.isMeasuring = false
                    // A request that came meanwhile slowed it down.
                    guard let pace, state.members.contains(member), report.running == 0, report.served == served else { return }
                    state.reports[member.id]?.measured = Measured(health: health, pace: pace)
                }
            }
        }
    }

    /// Asks the other computers what they can take, all at once.
    public func refresh() async {
        let others = state.withLock { $0.members.filter { !$0.isHere } }
        await withTaskGroup(of: Void.self) { group in
            for member in others {
                group.addTask {
                    let (health, problem, studio) = await Self.ask(member)
                    // Changed meanwhile, its answer says nothing.
                    guard self.state.withLock({ $0.members.contains(member) }) else { return }
                    self.learn(member.id, health, problem, studio)
                }
            }
        }
        measure()
    }

    /// The longest context among those that answer to all: a conversation that grows moves to one that holds it.
    public var context: Int? { state.withLock { state in state.members.filter { !state.reserved.contains($0.id) }.compactMap { state.reports[$0.id]?.health?.context }.max() } }

    // MARK: The choice

    /// Who gets a request, counted as running there until `leave`. Nil when nobody is left. With `onlyHere`, another Mac has chosen already.
    func take(_ request: FleetRequest, except tried: Set<String> = [], onlyHere: Bool = false, only id: String? = nil) -> (member: Member, health: NodeHealth)? {
        state.withLock { state in
            let open = state.members.compactMap { member -> (member: Member, health: NodeHealth, report: Report)? in
                guard !tried.contains(member.id), !onlyHere || member.isHere, id == member.id || id == nil && (onlyHere || !state.reserved.contains(member.id)), let report = state.reports[member.id], let health = report.health else { return nil }
                return (member, health, report)
            }
            let fitting = open.filter { request.fits($0.health) }
            let home = request.conversations.compactMap { state.homes[$0]?.member }.first
            // One that is loaded with something else counts as full, whatever the rule.
            func hasRoom(_ one: (member: Member, health: NodeHealth, report: Report)) -> Bool { !one.report.isStrained && isFree(one) }
            func isFree(_ one: (member: Member, health: NodeHealth, report: Report)) -> Bool {
                one.report.running < one.health.slots && (!one.health.sharesContext || request.fits(one.health, beside: one.report.tokens))
            }
            // Without a pace, a conversation stays where it has been read, and waits there if it must. It only moves up the list: a faster
            // computer soon reads it again, when a slower one would take longer than the wait.
            let place = fitting.firstIndex { $0.member.id == home }
            let usual = place.map { place in hasRoom(fitting[place]) ? fitting[place] : fitting[..<place].first(where: hasRoom) ?? fitting[place] }
                ?? fitting.first(where: hasRoom) ?? fitting.first(where: isFree)
                // All are busy: the shortest queue for what they do at once.
                ?? fitting.min { Double($0.report.running) / Double($0.health.slots) < Double($1.report.running) / Double($1.health.slots) }
                // Too long for all: the size is only a guess, and the longest context tells best.
                ?? open.max { $0.health.context ?? 0 < $1.health.context ?? 0 }
            guard var chosen = usual else { return nil }
            if state.rule == .turns, place == nil, let next = (fitting.contains(where: hasRoom) ? fitting.filter(hasRoom) : fitting).min(by: { state.given[$0.member.id] ?? 0 < state.given[$1.member.id] ?? 0 }) { chosen = next }
            // Next to others that are measured, the worst is feared of one that is not, even the first of the list.
            let isKnown = fitting.contains { $0.report.pace != nil }
            func pace(_ one: (member: Member, health: NodeHealth, report: Report)) -> Pace? {
                one.report.pace ?? (isKnown && one.report.isUnmeasured ? .feared : nil)
            }
            if state.rule == .fastest, let now = pace(chosen) {
                func end(_ one: (member: Member, health: NodeHealth, report: Report), _ pace: Pace) -> Double {
                    request.seconds(pace, one.health, one.report, hasRoom: isFree(one), isKnown: one.member.id == home) * one.report.slowdown
                }
                var least = end(chosen, now)
                for one in fitting {
                    // Clearly sooner: these are only guesses, and a conversation should not wander.
                    if let pace = pace(one), case let seconds = end(one, pace), seconds < least * 0.7 { (chosen, least) = (one, seconds) }
                }
            }
            let id = chosen.member.id
            state.reports[id]?.running += 1
            state.reports[id]?.tokens += request.tokens
            if !request.names.isEmpty, !request.onlyCounts {
                state.turn += 1
                if place == nil { state.given[id] = state.turn }
                for name in request.names { state.homes[name] = (id, state.turn) }
                if state.homes.count > Self.homeLimit {
                    let recent = state.turn - Self.homeLimit / 2
                    state.homes = state.homes.filter { $0.value.turn > recent }
                }
            }
            return (chosen.member, chosen.health)
        }
    }

    enum Outcome: Equatable {
        case served
        /// It could not, and may work for the next request.
        case missed
        /// Nothing more goes there until `refresh` finds it well.
        case lost(Problem)
    }

    func leave(_ id: String, _ request: FleetRequest, _ outcome: Outcome) {
        state.withLock { state in
            guard var report = state.reports[id] else { return }
            report.running = max(0, report.running - 1)
            report.tokens = max(0, report.tokens - request.tokens)
            switch outcome {
            case .served: (report.served, report.servedAt) = (report.served + 1, .now)
            case .missed: report.missed += 1
            case .lost(let problem):
                report.missed += 1
                // The app itself tells of its own model.
                if id != Member.here { (report.health, report.problem) = (nil, problem) }
            }
            state.reports[id] = report
        }
    }

    // MARK: The other computers

    private static func ask(_ member: Member) async -> (NodeHealth?, Problem?, StudioShelf?) {
        await withCheckedContinuation { done in
            Thread.detachNewThread { done.resume(returning: look(member)) }
        }
    }

    static func look(_ member: Member) -> (NodeHealth?, Problem?, StudioShelf?) {
        guard let (status, list) = Wire.get("/v1/models", from: member) else { return (nil, .unreachable, nil) }
        if status == 401 || status == 403 { return (nil, .refusedKey, nil) }
        guard status == 200 else { return (nil, .noModel, nil) }
        if let own = NodeHealth.kanonotan(list) { return (own, nil, nil) }
        if let (status, more) = Wire.get("/api/v1/models", from: member), status == 200, let studio = StudioShelf(more) {
            let health = NodeHealth.studio(more, wanted: member.wanted)
            return (health, health == nil ? .noModel : nil, studio)
        }
        let health = NodeHealth.other(list, wanted: member.wanted)
        return (health, health == nil ? .noModel : nil, nil)
    }
}

/// What the choice needs to know of a request.
struct FleetRequest: Sendable {
    static let paths: Set<String> = ["/v1/chat/completions", "/v1/completions", "/v1/messages", "/v1/messages/count_tokens", "/v1/responses"]

    let body: Data
    /// What this conversation is known by from now on: its instructions with its first message, then that message alone.
    let names: [Int]
    /// Those that may tell where it began, the surest first. Agents sent out together can begin with the same words:
    /// the message alone only counts once there is an answer, for the apps whose instructions change on the way.
    let conversations: [Int]
    /// A guess of the size of the prompt.
    let tokens: Int
    /// The name of the model that is asked for.
    let model: String?
    private let answer: Int
    /// It asks for the size of a prompt: nothing of the conversation is read.
    let onlyCounts: Bool
    /// Where the body names the model, with the quotes.
    private let name: Range<Int>?

    init?(_ body: Data, path: String = "") {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        self.body = body
        model = object["model"] as? String
        onlyCounts = path.hasSuffix("/count_tokens")
        let (messages, _) = TextRecorder.messages(in: body)
        if let first = messages.first(where: { $0.role == "user" })?.text {
            // Claude Code begins its instructions with a line that is new at each request.
            let rules = messages.prefix { $0.role != "user" }.map { $0.text.replacing(/x-anthropic-billing-header[^\n]*/, with: "") }
            names = [(rules + [first]).hashValue, first.hashValue]
        } else { names = [] }
        conversations = messages.contains { $0.role == "assistant" } ? names : Array(names.prefix(1))
        let tools = object["tools"].flatMap { try? JSONSerialization.data(withJSONObject: $0) }?.count ?? 0
        // Plain English has four bytes to a token, names and numbers little more than two. Rather too many than too few:
        // some servers cut what is too long without a word.
        tokens = (messages.reduce(tools) { $0 + $1.text.utf8.count }) * 2 / 5
        answer = ["max_tokens", "max_completion_tokens", "max_output_tokens"].lazy.compactMap { (object[$0] as? NSNumber)?.intValue }.first { $0 > 0 } ?? 2_048
        name = Self.name(in: body)
    }

    /// Whether the prompt and a fair part of the answer find room, beside what already runs there.
    func fits(_ health: NodeHealth, beside other: Int = 0) -> Bool {
        guard let context = health.context else { return true }
        return other + tokens + min(answer, context / 4) <= context
    }

    /// How long until the answer is whole.
    func seconds(_ pace: Pace, _ health: NodeHealth, _ report: Fleet.Report, hasRoom: Bool, isKnown: Bool) -> Double {
        // Agents mostly answer with a few lines or the call of a tool.
        let written = Double(min(answer, 300)) * pace.write
        // What it has read of this conversation, it does not read again.
        let own = Double(isKnown ? tokens / 10 : tokens) * pace.read + written
        let slots = Double(health.slots)
        if hasRoom { return own * (1 + Double(report.running) / 2) }
        return own * (1 + (slots - 1) / 2) + (Double(report.tokens) * pace.read + Double(report.running) * written) / slots
    }

    /// The same bytes but for the name of the model: what the cache of the server knows stays as it was.
    func body(for model: String) -> Data {
        guard let quoted = try? JSONSerialization.data(withJSONObject: model, options: [.fragmentsAllowed, .withoutEscapingSlashes]) else { return body }
        guard let name else {
            guard let start = body.firstIndex(of: UInt8(ascii: "{")) else { return body }
            let isEmpty = body[(start + 1)...].first { !Self.isSpace($0) } == UInt8(ascii: "}")
            return body[...start] + Data("\"model\":".utf8) + quoted + (isEmpty ? Data() : Data(",".utf8)) + body[(start + 1)...]
        }
        return body[..<(body.startIndex + name.lowerBound)] + quoted + body[(body.startIndex + name.upperBound)...]
    }

    private static func isSpace(_ byte: UInt8) -> Bool { [32, 9, 10, 13].contains(byte) }

    /// The value of `model` in the object itself, not in one inside it.
    private static func name(in body: Data) -> Range<Int>? {
        body.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Range<Int>? in
            var place = 0, depth = 0
            func string() -> Range<Int> {
                let start = place
                place += 1
                while place < bytes.count, bytes[place] != UInt8(ascii: "\"") { place += bytes[place] == UInt8(ascii: "\\") ? 2 : 1 }
                place = min(place + 1, bytes.count)
                return start..<place
            }
            func space() { while place < bytes.count, isSpace(bytes[place]) { place += 1 } }
            while place < bytes.count {
                switch bytes[place] {
                case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1; place += 1
                case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1; place += 1
                case UInt8(ascii: "\""):
                    let word = string()
                    guard depth == 1, bytes[word].elementsEqual("\"model\"".utf8) else { continue }
                    space()
                    guard place < bytes.count, bytes[place] == UInt8(ascii: ":") else { continue }
                    place += 1
                    space()
                    return place < bytes.count && bytes[place] == UInt8(ascii: "\"") ? string() : nil
                default: place += 1
                }
            }
            return nil
        }
    }
}
