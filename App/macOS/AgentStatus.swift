import KanonotanKit

/// What the `kanonotan` command tells agents of the computers.
extension AppModel {
    /// Where their questions go: the shared address, or the model of this Mac.
    func port() -> ControlReply {
        if let refusal = server.refusal { return .refused(refusal) }
        if machines.isSharing { return .port(machines.port) }
        return machines.here().map { .port($0.port) } ?? .refused("no model runs in Kanonotan now")
    }

    func status() async -> ControlReply {
        if let refusal = server.refusal { return .refused(refusal) }
        guard machines.isSharing else {
            let here = machines.here()?.health
            return .status(SwarmStatus(isShared: false, computers: [.init(name: ServeSettings.clientName, isThisMac: true, state: here == nil ? .noModel : .ready, health: here, load: freshLoad(), shelf: shelf())]))
        }
        // What the other Macs hold is only read while their rows are on screen.
        await withTaskGroup { group in
            for peer in swarm.peers where machines.reports[peer.id.uuidString]?.problem != .unreachable { group.addTask { await self.swarm.lookAtShelf(of: peer.id) } }
        }
        let computers = machines.rows.compactMap { row -> SwarmStatus.Computer? in
            guard let name = machines.names[row.id] else { return nil }
            let report = machines.reports[row.id], isHere: Bool, isOn: Bool, shelf: SwarmShelf?
            switch row {
            case .here: (isHere, isOn, shelf) = (true, machines.usesHere, self.shelf())
            case .node(let node): (isHere, isOn, shelf) = (false, node.isOn, swarm.shelves[node.id] ?? nil)
            }
            let state: SwarmStatus.State = if !isOn { .off } else if report?.health != nil { .ready } else {
                switch report?.problem {
                case .noModel: .noModel
                case .refusedKey: .refusedKey
                case .unreachable, nil: isHere ? .noModel : .unreachable
                }
            }
            return .init(name: name, isThisMac: isHere, state: state, health: isOn ? report?.health : nil, pace: report?.pace, load: report?.load,
                         running: report?.running ?? 0, isStrained: report?.isStrained ?? false, shelf: shelf)
        }
        return .status(SwarmStatus(isShared: true, computers: computers))
    }
}
