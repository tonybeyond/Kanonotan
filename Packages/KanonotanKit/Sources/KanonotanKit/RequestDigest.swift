import Foundation

/// What a Mac tells the others of its requests: sizes, times and speeds, never a text.
public struct RequestDigest: Codable, Hashable, Sendable {
    /// The latest, the oldest first.
    public private(set) var entries: [RequestJournal.Entry]
    public private(set) var paces: [RequestJournal.Pace]
    public private(set) var totals: RequestJournal.Totals
    /// As the user reads it; nil while none runs.
    public private(set) var model: String?
    public let load: MacLoad
    /// On the clock of the Mac that tells.
    private let now: Date
    /// The PCs that a primary Mac gives requests to: the others do not ask them. Nil from a version that does not tell them.
    public private(set) var others: [Other]?

    static let limit = 50

    /// A PC, as the Mac that gives it requests knows it.
    public struct Other: Codable, Hashable, Identifiable, Sendable {
        /// That of the Mac that tells.
        public let id: UUID
        public private(set) var name: String
        public let isAnswering: Bool
        public private(set) var model: String?
        /// Nil where the PC does not tell it.
        public let load: MacLoad?
        public private(set) var entries: [RequestJournal.Entry]
        public private(set) var paces: [RequestJournal.Pace]
        public private(set) var totals: RequestJournal.Totals

        public init(_ node: Node, _ report: Fleet.Report?, log: FleetLog) {
            let id = node.id.uuidString
            (self.id, name, isAnswering, load) = (node.id, node.name, report?.health != nil, report?.load)
            model = report?.health.map { $0.title ?? $0.model }
            (entries, paces, totals) = (told(log.entries(of: id)), log.paces(of: id), log.totals(of: id))
        }

        fileprivate func received(_ shift: Double, at here: Date) -> Other {
            var new = self
            (new.name, new.model) = (String(name.prefix(100)), model.map { String($0.prefix(200)) })
            (new.entries, new.paces, new.totals) = (sound(entries, shift), sound(paces, shift, at: here), sound(totals))
            return new
        }
    }

    public init(_ journal: RequestJournal, model: String?, load: MacLoad, others: [Other]? = nil, now: Date = .now) {
        (entries, paces, totals) = (told(journal.entries), journal.paces, journal.totals)
        (self.model, self.load, self.others, self.now) = (model, load, others?.suffix(Self.mostOthers), now)
    }

    private static let mostOthers = 20

    /// On the clock of this Mac, and without what no computer could have done.
    func received(at here: Date = .now) -> RequestDigest {
        let shift = here.timeIntervalSince(now)
        var new = self, ids: Set<UUID> = []
        new.model = model.map { String($0.prefix(200)) }
        (new.entries, new.paces, new.totals) = (sound(entries, shift), sound(paces, shift, at: here), sound(totals))
        new.others = others?.prefix(Self.mostOthers).filter { ids.insert($0.id).inserted }.map { $0.received(shift, at: here) }
        return new
    }
}

/// The latest, without the words of an engine: they could repeat some of the request.
private func told(_ entries: [RequestJournal.Entry]) -> [RequestJournal.Entry] {
    entries.suffix(RequestDigest.limit).map { entry in
        guard case .failed = entry.step else { return entry }
        var entry = entry
        entry.step = .failed("")
        return entry
    }
}

private func sound(_ count: Int64) -> Int64 { min(max(count, 0), 1 << 50) }
private func sound(_ figure: Double?) -> Double? { figure.map { min(max($0, 0), 1e6) } }

private func sound(_ entries: [RequestJournal.Entry], _ shift: Double) -> [RequestJournal.Entry] {
    var ids: Set<Int> = []
    return told(entries).filter { ids.insert($0.id).inserted }.map { entry in
        var entry = entry
        entry.start += shift
        (entry.prompt, entry.read, entry.written) = (sound(entry.prompt), sound(entry.read), sound(entry.written))
        entry.cached = entry.cached.map { min(sound($0), entry.prompt) }
        (entry.wait, entry.writingSpeed, entry.readingSpeed, entry.readSpeed) = (sound(entry.wait), sound(entry.writingSpeed), sound(entry.readingSpeed), sound(entry.readSpeed))
        return entry
    }
}

/// One a second: more than a minute of them is no measure.
private func sound(_ paces: [RequestJournal.Pace], _ shift: Double, at here: Date) -> [RequestJournal.Pace] {
    paces.suffix(RequestDigest.limit * 2).sorted { $0.date < $1.date }.compactMap { pace in
        let date = pace.date + shift, age = here.timeIntervalSince(date)
        return age > -2 && age <= 62 ? RequestJournal.Pace(date: date, reading: min(max(pace.reading, 0), 1e6), writing: min(max(pace.writing, 0), 1e6)) : nil
    }
}

private func sound(_ totals: RequestJournal.Totals) -> RequestJournal.Totals {
    RequestJournal.Totals(read: sound(totals.read), cached: min(sound(totals.cached), sound(totals.read)), written: sound(totals.written))
}
