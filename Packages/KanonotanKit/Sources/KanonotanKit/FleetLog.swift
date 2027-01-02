import Foundation
import Synchronization

/// The requests that this Mac passed on to the other computers. It is all that is known of those of a PC, which keeps no journal for others.
public final class FleetLog: Sendable {
    private struct Work {
        let member: String
        var entry: RequestJournal.Entry
        var text: RequestText
        var reply = ReplyReader()
        var last: Date?
    }

    private struct State {
        var count = 0
        var works: [Work] = []
        /// The pieces of the answers of each computer, by second. Servers send one for each token.
        var pieces: [String: [Int: Int]] = [:]
        var totals: [String: RequestJournal.Totals] = [:]
    }

    static let limit = 200
    private let state = Mutex(State())

    func begin(_ member: String, at date: Date = .now) -> Int {
        state.withLock { state in
            state.count += 1
            var entry = RequestJournal.Entry(id: state.count, start: date)
            entry.step = .reading
            state.works.append(Work(member: member, entry: entry, text: RequestText(id: state.count, date: date, sender: nil, origin: nil)))
            while state.works.count > Self.limit, let place = state.works.firstIndex(where: { !$0.entry.isRunning }) { state.works.remove(at: place) }
            return state.count
        }
    }

    /// Part of the answer. Only its figures stay.
    func received(_ data: Data, _ id: Int, at date: Date = .now) {
        state.withLock { state in
            guard let place = state.works.lastIndex(where: { $0.entry.id == id }) else { return }
            var work = state.works[place]
            // Else the whole of it would be copied for each piece.
            state.works[place].reply = ReplyReader()
            let before = work.reply.pieces
            work.reply.take(data, into: &work.text)
            work.text.forget()
            let new = work.reply.pieces - before
            if new > 0 {
                if work.entry.wait == nil { work.entry.wait = date.timeIntervalSince(work.entry.start) }
                (work.entry.step, work.last) = (.writing, date)
                work.entry.written = Int64(work.reply.pieces)
                let second = Int(date.timeIntervalSince1970)
                var all = state.pieces[work.member] ?? [:]
                all[second, default: 0] += new
                if all.count > 70 { all = all.filter { $0.key > second - 65 } }
                state.pieces[work.member] = all
            }
            state.works[place] = work
        }
    }

    enum End: Equatable { case done, cancelled, failed(Int), unreachable }

    func end(_ id: Int, _ end: End) {
        state.withLock { state in
            guard let place = state.works.lastIndex(where: { $0.entry.id == id }) else { return }
            // Nothing began there.
            if end == .unreachable { state.works.remove(at: place); return }
            var work = state.works[place]
            work.reply.end(into: &work.text)
            work.text.forget()
            work.entry.prompt = work.text.prompt ?? 0
            work.entry.cached = work.text.cached.map { min($0, work.entry.prompt) }
            if let written = work.text.written { work.entry.written = written }
            // From the first piece to the last one.
            if let wait = work.entry.wait, let last = work.last, case let seconds = last.timeIntervalSince(work.entry.start) - wait, seconds > 0.1, work.entry.written > 1 {
                work.entry.writingSpeed = Double(work.entry.written - 1) / seconds
            }
            switch end {
            // The client left once it had all.
            case .cancelled where work.reply.isWhole: work.entry.step = .done
            case .cancelled: work.entry.step = .cancelled
            case .failed(let status): work.entry.step = .failed("HTTP \(status)")
            // It broke off, or told an error in place of the answer. Its words could repeat some of the request.
            case .done where work.reply.isCut || work.text.failure != nil: work.entry.step = .failed("")
            default: work.entry.step = .done
            }
            if work.entry.step == .done { work.entry.read = work.entry.prompt }
            (work.reply, work.text) = (ReplyReader(), RequestText(id: id, date: work.entry.start, sender: nil, origin: nil))
            state.works[place] = work
            let own = RequestJournal.Totals(read: work.entry.read, cached: min(work.entry.cached ?? 0, work.entry.read), written: work.entry.written)
            state.totals[work.member] = (state.totals[work.member] ?? RequestJournal.Totals()) + own
        }
    }

    /// The oldest first.
    public func entries(of member: String) -> [RequestJournal.Entry] { state.withLock { $0.works.filter { $0.member == member }.map(\.entry) } }

    /// Of what ended, since the app opened.
    public func totals(of member: String) -> RequestJournal.Totals { state.withLock { $0.totals[member] ?? RequestJournal.Totals() } }

    /// Of the last minute, without the second under way. Empty when nothing was written.
    public func paces(of member: String, at now: Date = .now) -> [RequestJournal.Pace] {
        let end = Int(now.timeIntervalSince1970), all = state.withLock { $0.pieces[member] ?? [:] }
        guard all.contains(where: { $0.key >= end - 60 }) else { return [] }
        return ((end - 60)..<end).map { RequestJournal.Pace(date: Date(timeIntervalSince1970: Double($0)), reading: 0, writing: Double(all[$0] ?? 0)) }
    }
}
