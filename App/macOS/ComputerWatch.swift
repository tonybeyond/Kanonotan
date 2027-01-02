import KanonotanKit
import Observation
import SwiftUI

/// What each computer does and uses, for the window of the requests. The others are asked only while it is on screen.
@Observable final class ComputerWatch {
    struct Sample: Hashable { let date: Date; let load: MacLoad }

    enum Telling: Hashable {
        /// Not known yet.
        case asked
        /// This Mac, and one that tells its requests.
        case all
        /// An older Kanonotan: its load, and the requests that this Mac gave it.
        case older
        /// A PC: the requests that this Mac gave it, and its load where the small program runs.
        case passed
        /// A PC that the primary Mac gives requests to, as it tells this one.
        case told
        case nothing
    }

    struct One: Hashable {
        var telling = Telling.asked
        var entries: [RequestJournal.Entry] = []
        var paces: [RequestJournal.Pace] = []
        var totals = RequestJournal.Totals()
        var model: String?
        /// Of the last minute. A gap is a time when it did not tell.
        var samples: [Sample] = []
        /// When it was last asked, answered or not.
        var end = Date.now
    }

    nonisolated static let span = 60.0
    private(set) var all: [String: One] = [:]
    /// The PCs that the primary Mac tells of, while this one only answers it.
    struct Other: Hashable { let id: String; let name: String }
    private(set) var others: [Other] = []

    /// Until the task of the window ends. Each by itself: one that is asleep takes seconds to fail.
    func follow(_ rows: [Machines.Row], of app: AppModel) async {
        let ids = Set(rows.map(\.id))
        (all, others) = (all.filter { ids.contains($0.key) }, [])
        await withTaskGroup(of: Void.self) { group in
            for row in rows { group.addTask { await self.follow(row, of: app) } }
        }
    }

    private func follow(_ row: Machines.Row, of app: AppModel) async {
        var misses = 0
        while !Task.isCancelled {
            var pause = 2
            if app.isOnSight(RequestsView.window) {
                switch row {
                case .here: take(app.freshLoad(), row.id) { $0.telling = .all }
                case .node(let node) where node.isPaired == true: pause = await ask(node, app, &misses)
                case .node: read(row.id, app)
                }
            }
            try? await Task.sleep(for: .seconds(pause))
        }
    }

    private func take(_ load: MacLoad?, _ id: String, _ change: (inout One) -> Void) {
        var one = all[id] ?? One()
        change(&one)
        one.end = .now
        if let load { one.samples.append(Sample(date: one.end, load: load)) }
        one.samples.removeAll { one.end.timeIntervalSince($0.date) > Self.span + 4 }
        all[id] = one
    }

    /// Returns how long to leave it alone.
    private func ask(_ node: Node, _ app: AppModel, _ misses: inout Int) async -> Int {
        let sight = await app.swarm.look(at: node.id), id = node.id.uuidString
        guard !Task.isCancelled else { return 0 }
        switch sight {
        case .requests(let digest):
            misses = 0
            take(digest.load, id) { ($0.telling, $0.entries, $0.paces, $0.totals, $0.model) = (.all, digest.entries, digest.paces, digest.totals, digest.model) }
            hear(digest.others ?? [], from: node, app)
            return 2
        case .load(let load):
            misses = 0
            take(load, id) { one in
                one.telling = .older
                passed(&one, id, app)
            }
            return 5
        case .nothing:
            misses += 1
            // One answer may be lost on the way.
            take(nil, id) { one in
                guard misses > 1 else { return }
                (one.telling, one.paces, one.model) = (.nothing, [], nil)
                // Nobody knows how they went on.
                one.entries.removeAll(where: \.isRunning)
            }
            if misses > 1 { hear([], from: node, app) }
            return misses > 1 ? 6 : 1
        }
    }

    private func hear(_ told: [RequestDigest.Other], from node: Node, _ app: AppModel) {
        guard app.swarm.role == .secondary(node.id) else {
            // It was the primary until now, and no other one tells of any.
            if case .secondary = app.swarm.role { return }
            return forget()
        }
        // Not under the id that this Mac may know it by.
        func id(_ one: RequestDigest.Other) -> String { "told " + one.id.uuidString }
        let new = told.map { Other(id: id($0), name: $0.name) }
        for gone in others where !new.contains(where: { $0.id == gone.id }) { all[gone.id] = nil }
        if new != others { others = new }
        for one in told {
            take(one.load, id(one)) { ($0.telling, $0.entries, $0.paces, $0.totals, $0.model) = (one.isAnswering ? .told : .nothing, one.entries, one.paces, one.totals, one.model) }
        }
    }

    private func forget() {
        for one in others { all[one.id] = nil }
        if !others.isEmpty { others = [] }
    }

    private func read(_ id: String, _ app: AppModel) {
        let report = app.machines.reports[id]
        take(report?.load, id) { one in
            one.telling = report?.health != nil ? .passed : report?.problem != nil ? .nothing : .asked
            passed(&one, id, app)
        }
    }

    /// What this Mac gave to one that does not tell its requests.
    private func passed(_ one: inout One, _ id: String, _ app: AppModel) {
        let log = app.machines.log
        (one.entries, one.paces, one.totals) = (log.entries(of: id), log.paces(of: id), log.totals(of: id))
        one.model = app.machines.reports[id]?.health.map { $0.title ?? $0.model }
    }
}

/// One computer, as the window shows it.
struct Computer: Identifiable {
    let id: String
    let name: String
    /// Its place among them, which gives its shade in the charts.
    let rank: Int
    let now: ComputerWatch.One

    var isHere: Bool { id == Fleet.Member.here }
    var running: [RequestJournal.Entry] { now.entries.filter(\.isRunning) }
}

extension AppModel {
    /// This Mac, those of its swarm, and the PCs that it gives requests to.
    var computers: [Machines.Row] {
        machines.rows.filter { row in
            switch row {
            case .here: true
            case .node(let node): node.isPaired == true || node.isOn && machines.isSharing
            }
        }
    }

    /// The PCs, for the other Macs: only the primary one gives them requests.
    private var passedOn: [RequestDigest.Other]? {
        guard swarm.role == .primary, machines.isSharing else { return nil }
        return machines.rows.compactMap { row in
            guard case .node(let node) = row, node.isPaired != true, node.isOn else { return nil }
            return RequestDigest.Other(node, machines.reports[row.id], log: machines.log)
        }
    }

    func requests() -> RequestDigest {
        RequestDigest(server.journal, model: server.isRunning ? startable.first(where: isServing)?.title ?? server.model : nil, load: freshLoad(), others: passedOn)
    }
}
