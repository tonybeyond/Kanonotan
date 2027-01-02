import Foundation

/// A request the engine works on, as its status gives it. Splash tells its size and progress, never its text.
public struct LiveRequest: Hashable, Sendable {
    public enum Phase: Hashable, Sendable { case waiting, reading, writing }

    public let id: Int64
    public let phase: Phase
    public let prompt: Int64
    /// Of the prompt, with what the cache spared.
    public let read: Int64
    public let written: Int64
    /// Since it came, in seconds.
    public let age: Double
}

/// The requests of the running server, from its status while they run and from its log at their start and end.
public struct RequestJournal: Equatable, Sendable {
    public struct Entry: Identifiable, Hashable, Codable, Sendable {
        public enum Step: Hashable, Codable, Sendable {
            case waiting, reading, writing, done, cancelled
            /// With Splash's words.
            case failed(String)
        }

        public let id: Int
        /// The engine's number, which starts again at 1 with the engine.
        public let number: Int64
        public internal(set) var start: Date
        public internal(set) var step = Step.waiting
        public internal(set) var prompt: Int64 = 0
        public internal(set) var cached: Int64?
        public internal(set) var read: Int64 = 0
        public internal(set) var written: Int64 = 0
        /// Until the first word, in seconds.
        public internal(set) var wait: Double?
        /// While writing: over the last seconds; then Splash's figure for the whole answer.
        public internal(set) var writingSpeed: Double?
        public internal(set) var readingSpeed: Double?
        /// Once read: over the whole prompt, without the wait or what the cache spared. Nil for a few tokens, which tell nothing.
        public internal(set) var readSpeed: Double?
        fileprivate var samples: [Sample] = []
        fileprivate var absences = 0
        /// As llama.cpp tells it on its way through a prompt.
        fileprivate var wholePrompt: Int64 = 0
        fileprivate var wasCancelled = false
        /// Whether its reading showed as it went.
        fileprivate var wasSeenReading = false

        /// What the others are told: not how the speeds were found.
        private enum CodingKeys: String, CodingKey { case id, number, start, step, prompt, cached, read, written, wait, writingSpeed, readingSpeed, readSpeed }

        init(id: Int, number: Int64 = 0, start: Date) { (self.id, self.number, self.start) = (id, number, start) }

        fileprivate var tokens: Totals {
            // Past the first word, or done, the whole prompt was read.
            let read = step == .done || wait != nil || written > 0 ? prompt : min(read, prompt)
            return Totals(read: read, cached: min(cached ?? 0, read), written: written)
        }

        public var isRunning: Bool { [.waiting, .reading, .writing].contains(step) }
    }

    fileprivate struct Sample: Hashable { let date: Date, phase: LiveRequest.Phase, count: Int64 }

    /// The speed of all requests together at one moment.
    public struct Pace: Hashable, Identifiable, Codable, Sendable {
        public let date: Date
        public let reading: Double
        public let writing: Double
        public var id: Date { date }
    }

    /// In tokens, of all requests since the server started.
    public struct Totals: Hashable, Codable, Sendable {
        /// With what came from the cache.
        public var read: Int64 = 0
        public var cached: Int64 = 0
        public var written: Int64 = 0

        public init(read: Int64 = 0, cached: Int64 = 0, written: Int64 = 0) { (self.read, self.cached, self.written) = (read, cached, written) }

        public static func + (a: Totals, b: Totals) -> Totals { Totals(read: a.read + b.read, cached: a.cached + b.cached, written: a.written + b.written) }
    }

    /// Of those that ended, some of which are no longer in the list.
    private var ended = Totals()
    public var totals: Totals { running.reduce(ended) { $0 + $1.tokens } }

    /// The oldest first.
    public private(set) var entries: [Entry] = []
    /// Of the last minute.
    public private(set) var paces: [Pace] = []
    /// How many ever came, to tell a server in use from an idle one.
    public private(set) var count = 0
    /// Entries before this one belong to an engine that is gone, and their numbers are used again.
    private var engineStart = 0

    static let limit = 200
    static let window = 4.0

    public init() {}

    public var running: [Entry] { entries.filter(\.isRunning) }

    private func place(of number: Int64) -> Int? { entries.lastIndex { $0.number == number && $0.id >= engineStart } }

    private mutating func add(_ number: Int64, at start: Date) -> Int {
        entries.append(Entry(id: count, number: number, start: start))
        count += 1
        if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
        return entries.count - 1
    }

    mutating func take(_ status: ServerStatus, at now: Date = .now) {
        let taken = now - status.age
        for live in status.requests {
            let index = place(of: live.id) ?? add(live.id, at: taken - live.age)
            // An older status may still list one whose end the log told.
            guard entries[index].isRunning else { continue }
            var entry = entries[index]
            entry.absences = 0
            entry.step = switch live.phase { case .waiting: .waiting; case .reading: .reading; case .writing: .writing }
            (entry.prompt, entry.read, entry.written) = (max(live.prompt, entry.wholePrompt), live.read, live.written)
            let count = live.phase == .writing ? live.written : live.read
            // Neither the wait nor the other phase counts in a speed, and the same status seen twice tells nothing.
            entry.samples.removeAll { $0.phase != live.phase }
            let last = entry.samples.last
            // Prompts are read in blocks that may take seconds: the speed runs from one block to another, not to a moment between.
            if live.phase != .waiting, last.map({ taken.timeIntervalSince($0.date) > 0.1 && (live.phase == .writing || $0.count != count) }) ?? true {
                entry.samples.append(Sample(date: taken, phase: live.phase, count: count))
            }
            while entry.samples.count > 2, taken.timeIntervalSince(entry.samples[0].date) > Self.window { entry.samples.removeFirst() }
            entry.readingSpeed = live.phase == .reading ? Self.speed(entry.samples) : nil
            if entry.readingSpeed ?? 0 > 0 { entry.wasSeenReading = true }
            entry.writingSpeed = live.phase == .writing ? Self.speed(entry.samples) : nil
            entries[index] = entry
        }
        let listed = Set(status.requests.map(\.id))
        for index in entries.indices where entries[index].isRunning && !listed.contains(entries[index].number) {
            // Its last line is on the way. Should it never come, the request does not stay for ever.
            (entries[index].readingSpeed, entries[index].writingSpeed) = (nil, nil)
            entries[index].absences += 1
            if entries[index].absences > 10 { finish(index, .done) }
        }
        paces.removeAll { now.timeIntervalSince($0.date) > 60 }
        // A minute without anything: nothing is left to show, nor to update.
        if running.isEmpty, paces.allSatisfy({ $0.reading == 0 && $0.writing == 0 }) { paces = []; return }
        paces.append(Pace(date: now, reading: running.compactMap(\.readingSpeed).reduce(0, +), writing: running.compactMap(\.writingSpeed).reduce(0, +)))
    }

    private static func speed(_ samples: [Sample]) -> Double? {
        guard let first = samples.first, let last = samples.last, last.count >= first.count else { return nil }
        let seconds = last.date.timeIntervalSince(first.date)
        return seconds > 0.1 ? Double(last.count - first.count) / seconds : nil
    }

    /// A line such as `2026-12-29 16:11:26 Done · request 1 · input 55 · cached 0 · output 22 · TTFT 0.7s · 22.0 tok/s`.
    mutating func take(line: some StringProtocol) {
        // `… TTFT of request 1: 657.162 ms: own prefill …`
        if let found = String(line).firstMatch(of: /TTFT of request (\d+): ([\d.]+) ms/), let number = Int64(found.1), let index = place(of: number) {
            entries[index].wait = Double(found.2).map { $0 / 1000 }
            let fresh = entries[index].prompt - (entries[index].cached ?? 0)
            if fresh >= 256, let own = String(line).firstMatch(of: /own prefill ([\d.]+)/).flatMap({ Double($0.1) }), own > 0 {
                let speed = Double(fresh) * 1000 / own
                entries[index].readSpeed = speed
                // Read in one block, it never showed: the last minute gets it now.
                if !entries[index].wasSeenReading, let end = paces.last?.date {
                    paces = paces.map { end.timeIntervalSince($0.date) <= own / 1000 ? Pace(date: $0.date, reading: $0.reading + speed, writing: $0.writing) : $0 }
                }
            }
            return
        }
        let parts = line.components(separatedBy: " · ")
        guard parts.count >= 2, parts[0].count > 20, let number = Self.number(parts[1], after: "request ") else { return }
        let word = parts[0].dropFirst(20)
        guard ["Started", "Done", "Cancelled", "Error"].contains(word) else { return }
        func value(_ name: String) -> Int64? { parts.lazy.compactMap { Self.number($0, after: name + " ") }.first }
        let index = place(of: number) ?? add(number, at: Self.date(parts[0]) ?? .now)
        guard entries[index].isRunning else { return }
        var entry = entries[index]
        entry.prompt = value("input") ?? entry.prompt
        entry.cached = value("cached") ?? entry.cached
        if word != "Started" {
            entry.samples = []
            entry.readingSpeed = nil
            entry.written = value("output") ?? entry.written
            entry.wait = entry.wait ?? parts.lazy.compactMap { $0.hasPrefix("TTFT ") ? Double($0.dropFirst(5).dropLast()) : nil }.first
            entry.writingSpeed = parts.lazy.compactMap { $0.hasSuffix(" tok/s") ? Double($0.dropLast(6)) : nil }.first
            entries[index] = entry
            finish(index, word == "Done" ? .done : word == "Cancelled" ? .cancelled : .failed(parts.dropFirst(2).joined(separator: " · ")))
        } else { entries[index] = entry }
    }

    /// A line of llama.cpp, such as `0.08.690.200 I slot launch_slot_: id  0 | task 1 | processing task, is_child = 0`.
    /// It counts its time from `start`.
    mutating func take(llama line: some StringProtocol, since start: Date) {
        let line = String(line)
        if let found = line.firstMatch(of: /cancel task, id_task = (\d+)/), let number = Int64(found.1) {
            if let index = place(of: number) { entries[index].wasCancelled = true }
            return
        }
        guard let found = line.firstMatch(of: /^(\d+)\.(\d+)\.(\d+)\.\d+ . slot +(\w+): id +\d+ \| task (\d+) \| (.*)$/), let number = Int64(found.5) else { return }
        let text = found.6
        if found.4 == "launch_slot_" {
            if place(of: number) == nil { _ = add(number, at: start + (Double(found.1) ?? 0) * 60 + (Double(found.2) ?? 0) + (Double(found.3) ?? 0) / 1000) }
            return
        }
        guard let index = place(of: number), entries[index].isRunning else { return }
        if let part = text.firstMatch(of: /prompt processing, n_tokens = +(\d+), progress = ([\d.]+)/), let read = Double(part.1), let share = Double(part.2), share > 0 {
            // Told in hundredths: the first ones are the least exact.
            entries[index].wholePrompt = Int64((read / share).rounded())
        } else if let part = text.firstMatch(of: /prompt eval time = +([\d.]+) ms \/ +(\d+) tokens/), let time = Double(part.1), let fresh = Int64(part.2) {
            (entries[index].wait, entries[index].read) = (time / 1000, fresh)
            if fresh >= 256, time > 0 {
                let speed = Double(fresh) * 1000 / time
                entries[index].readSpeed = speed
                if !entries[index].wasSeenReading, let end = paces.last?.date {
                    paces = paces.map { end.timeIntervalSince($0.date) <= time / 1000 ? Pace(date: $0.date, reading: $0.reading + speed, writing: $0.writing) : $0 }
                }
            }
        } else if let part = text.firstMatch(of: /^ *eval time = +([\d.]+) ms \/ +(\d+) tokens/), let time = Double(part.1), let written = Int64(part.2) {
            entries[index].written = written
            entries[index].writingSpeed = time > 0 && written > 1 ? Double(written) * 1000 / time : nil
        } else if let part = text.firstMatch(of: /stop processing: n_tokens = (\d+)/), let all = Int64(part.1) {
            var entry = entries[index]
            (entry.samples, entry.readingSpeed) = ([], nil)
            // Its figures come only with a whole answer, whose last token is not counted here.
            if entry.wait != nil, !entry.wasCancelled {
                entry.prompt = max(all + 1 - entry.written, entry.read)
                entry.cached = entry.prompt - entry.read
                entry.read = entry.prompt
            } else {
                entry.prompt = max(entry.prompt, entry.wholePrompt)
                entry.writingSpeed = nil
            }
            entries[index] = entry
            finish(index, entry.wasCancelled ? .cancelled : .done)
        }
    }

    private mutating func finish(_ index: Int, _ step: Entry.Step) {
        entries[index].step = step
        ended = ended + entries[index].tokens
    }

    /// The engine starts again: it runs what it had to do under other numbers.
    mutating func restart() {
        ended = totals
        entries.removeAll(where: \.isRunning)
        engineStart = count
    }

    /// The server ended.
    mutating func end() {
        for index in entries.indices where entries[index].isRunning {
            finish(index, .cancelled)
            (entries[index].readingSpeed, entries[index].writingSpeed) = (nil, nil)
        }
        paces = []
    }

    private static func number(_ text: String, after prefix: String) -> Int64? {
        text.hasPrefix(prefix) ? Int64(text.dropFirst(prefix.count).replacing(",", with: "")) : nil
    }

    private static func date(_ text: String) -> Date? {
        let numbers = text.prefix(19).split { "- :".contains($0) }.compactMap { Int($0) }
        guard numbers.count == 6 else { return nil }
        return Calendar(identifier: .gregorian).date(from: DateComponents(year: numbers[0], month: numbers[1], day: numbers[2], hour: numbers[3], minute: numbers[4], second: numbers[5]))
    }
}
