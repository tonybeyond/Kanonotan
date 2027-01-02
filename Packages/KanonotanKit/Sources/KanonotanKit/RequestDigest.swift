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
        new.entries = entries.suffix(Self.limit).map { entry in
            var entry = entry
            entry.start += shift
            return entry
        }
        new.paces = paces.compactMap { pace in
            let date = pace.date + shift, age = here.timeIntervalSince(date)
            return age > -2 && age <= 62 ? RequestJournal.Pace(date: date, reading: min(max(pace.reading, 0), 1e6), writing: min(max(pace.writing, 0), 1e6)) : nil
        }
        func sound(_ count: Int64) -> Int64 { min(max(count, 0), 1 << 50) }
        new.totals = RequestJournal.Totals(read: sound(totals.read), cached: sound(totals.cached), written: sound(totals.written))
        return new
    }
}
