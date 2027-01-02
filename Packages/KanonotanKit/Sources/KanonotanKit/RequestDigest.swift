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

    static let limit = 50

    public init(_ journal: RequestJournal, model: String?, load: MacLoad, now: Date = .now) {
        entries = journal.entries.suffix(Self.limit).map { entry in
            guard case .failed = entry.step else { return entry }
            // The words of an engine could repeat some of the request.
            var entry = entry
            entry.step = .failed("")
            return entry
        }
        (paces, totals, self.model, self.load, self.now) = (journal.paces, journal.totals, model, load, now)
    }

    /// On the clock of this Mac, and without what no computer could have done.
    func received(at here: Date = .now) -> RequestDigest {
        let shift = here.timeIntervalSince(now)
        var new = self
        new.model = model.map { String($0.prefix(200)) }
        func sound(_ count: Int64) -> Int64 { min(max(count, 0), 1 << 50) }
        func sound(_ figure: Double?) -> Double? { figure.map { min(max($0, 0), 1e6) } }
        var ids: Set<Int> = []
        new.entries = entries.suffix(Self.limit).filter { ids.insert($0.id).inserted }.map { entry in
            var entry = entry
            entry.start += shift
            if case .failed = entry.step { entry.step = .failed("") }
            (entry.prompt, entry.read, entry.written) = (sound(entry.prompt), sound(entry.read), sound(entry.written))
            entry.cached = entry.cached.map { min(sound($0), entry.prompt) }
            (entry.wait, entry.writingSpeed, entry.readingSpeed, entry.readSpeed) = (sound(entry.wait), sound(entry.writingSpeed), sound(entry.readingSpeed), sound(entry.readSpeed))
            return entry
        }
        // One a second: more than a minute of them is no measure.
        new.paces = paces.suffix(Self.limit * 2).sorted { $0.date < $1.date }.compactMap { pace in
            let date = pace.date + shift, age = here.timeIntervalSince(date)
            return age > -2 && age <= 62 ? RequestJournal.Pace(date: date, reading: min(max(pace.reading, 0), 1e6), writing: min(max(pace.writing, 0), 1e6)) : nil
        }
        new.totals = RequestJournal.Totals(read: sound(totals.read), cached: min(sound(totals.cached), sound(totals.read)), written: sound(totals.written))
        return new
    }
}
