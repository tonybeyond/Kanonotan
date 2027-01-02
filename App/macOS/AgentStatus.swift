import KanonotanKit

/// What the `kanonotan` command tells agents of the computers.
extension AppModel {
    /// Where their questions go: the shared address, or the model of this Mac.
    func port() -> ControlReply {
        if let refusal = server.refusal { return .refused(refusal) }
        if machines.isSharing { return .port(machines.port, isShared: true) }
        return machines.here().map { .port($0.port, isShared: false) } ?? .refused("no model runs in Kanonotan now")
    }

    func status() async -> ControlReply {
        if let refusal = server.refusal { return .refused(refusal) }
        guard machines.isSharing else { return alone() }
        // What the other Macs hold is only read while their rows are on screen.
        await withTaskGroup { group in
            for case .node(let node) in machines.rows where node.isPaired == true && node.isOn && machines.reports[node.id.uuidString]?.problem != .unreachable {
                group.addTask { await self.swarm.lookAtShelf(of: node.id) }
            }
        }
        // The user may have changed it meanwhile.
        if let refusal = server.refusal { return .refused(refusal) }
        guard machines.isSharing else { return alone() }
        let computers = machines.rows.compactMap { row -> SwarmStatus.Computer? in
            guard let name = machines.names[row.id] else { return nil }
            let report = machines.reports[row.id], isHere: Bool, isOn: Bool, shelf: SwarmShelf?
            switch row {
            case .here: (isHere, isOn, shelf) = (true, machines.usesHere, self.shelf())
            case .node(let node): (isHere, isOn, shelf) = (false, node.isOn, node.isOn ? swarm.shelves[node.id] ?? nil : nil)
            }
            let state: SwarmStatus.State = if !isOn { .off } else if report?.health != nil { .ready } else {
                switch report?.problem {
                case .noModel: .noModel
                case .refusedKey: .refusedKey
                case .unreachable, nil: isHere ? .noModel : .unreachable
                }
            }
            return .init(name: name, isThisMac: isHere, state: state, health: isOn ? report?.health : nil, pace: report?.pace, load: report?.load,
                         running: report?.running ?? 0, isStrained: report?.isStrained ?? false, isByName: machines.isByName(row), shelf: shelf)
        }
        return .status(SwarmStatus(isShared: true, computers: computers))
    }

    private func alone() -> ControlReply {
        let here = machines.here()?.health
        return .status(SwarmStatus(isShared: false, computers: [.init(name: ServeSettings.clientName, isThisMac: true, state: here == nil ? .noModel : .ready, health: here, load: freshLoad(), shelf: shelf())]))
    }
}
