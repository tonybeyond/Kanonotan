import Foundation
import Synchronization

/// Gives each request to a computer of the fleet, and to another one when the first cannot answer.
extension Relay {
    private static let bodyLimit = 134_217_728

    /// The client, watched while the computers work: once it is gone, nobody does.
    private final class Watch: Sendable {
        private let state = Mutex((server: Int32(-1), isGone: false))
        private let isOver = DispatchSemaphore(value: 0)
        private let client: Int32

        init(_ client: Int32) {
            self.client = client
            Thread.detachNewThread { [self] in
                while Relay.read(client) != nil {}
                state.withLock { state in
                    state.isGone = true
                    if state.server >= 0 { shutdown(state.server, SHUT_RDWR) }
                }
                isOver.signal()
            }
        }

        var isGone: Bool { state.withLock { $0.isGone } }

        /// Below zero for none. False when the client is gone.
        @discardableResult func follow(_ server: Int32) -> Bool { state.withLock { $0.server = server; return !$0.isGone } }

        /// It takes nothing more.
        func leave() { state.withLock { $0.isGone = true } }

        /// The client reads the end of its answer first.
        func end() {
            shutdown(client, SHUT_WR)
            if isOver.wait(timeout: .now() + 2) == .timedOut {
                shutdown(client, SHUT_RDWR)
                isOver.wait()
            }
        }
    }

    func route(_ client: Int32, _ head: HTTPHead, _ start: Data, by fleet: Fleet) {
        if head.method == "GET", head.path == "/v1/models" { return Self.answer(client, 200, Self.models([(ServeSettings.clientName, fleet.context)] + fleet.open)) }
        guard head.method == "POST", FleetRequest.paths.contains(head.path) else { return Self.refuse(client, 404, "this address only takes the requests of a conversation") }
        guard let length = head.values("content-length").first.flatMap({ Int($0) }), length >= 0, head.values("transfer-encoding").isEmpty else {
            return Self.refuse(client, 411, "the request must tell its length")
        }
        guard length <= Self.bodyLimit else { return Self.refuse(client, 413, "the request is too large") }
        if head.values("expect").contains(where: { $0.lowercased() == "100-continue" }) { guard Self.write(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), to: client) else { return } }
        Self.limit(client, seconds: 60)
        var body = start
        body.reserveCapacity(length)
        while body.count < length { guard let more = Self.read(client) else { return }; body += more }
        guard let request = FleetRequest(Data(body.prefix(length)), path: head.path) else { return Self.refuse(client, 400, "the request is not JSON") }
        Self.limit(client, seconds: 0)

        let watch = Watch(client)
        defer { watch.end() }
        // From another Kanonotan, it goes no further, or two of them could send it back and forth.
        let isPassedOn = !head.values(HTTPHead.hop).isEmpty
        let wish = isPassedOn ? .any : fleet.wish(request.model)
        if wish == .unknown { return Self.refuse(client, 404, "no computer has the name that this request gives as its model") }
        let only: String? = if case .one(let id) = wish { id } else { nil }
        var tried: Set<String> = [], refusal: Data?
        while !watch.isGone, let (member, health) = fleet.take(request, except: tried, onlyHere: isPassedOn, only: only) {
            tried.insert(member.id)
            // This Mac has its own journal.
            let record = member.isHere || request.onlyCounts ? nil : fleet.log.begin(member.id)
            var status: Int?
            let (outcome, reply) = pass(request, head, to: member, member.isHere ? health : fleet.prepared(member, health), for: client, watch) { part in
                if status == nil { status = part.count < 12 ? 0 : Int(String(decoding: part.prefix(12).suffix(3), as: UTF8.self)) ?? 0 }
                if let record { fleet.log.received(part, record) }
            }
            if let record {
                fleet.log.end(record, watch.isGone ? .cancelled : status.map { $0 >= 400 ? .failed($0) : .done } ?? .unreachable)
            }
            fleet.leave(member.id, request, outcome)
            if outcome == .served { return }
            refusal = reply ?? refusal
        }
        guard !watch.isGone else { return }
        if let refusal { _ = Self.write(refusal, to: client) } else {
            _ = Self.write(Self.whole(503, Self.problem(only == nil ? "no computer can answer now, or only some that want to be asked by their own name" : "the computer that this request names cannot answer now")), to: client)
        }
    }

    /// With the words of a computer that refused, for the client if nobody does better.
    private func pass(_ request: FleetRequest, _ head: HTTPHead, to member: Fleet.Member, _ health: NodeHealth, for client: Int32, _ watch: Watch, told: (Data) -> Void) -> (Fleet.Outcome, Data?) {
        guard let server = member.isHere ? Self.connectHere(member.port) : Wire.open(member) else { return (.lost(.unreachable), nil) }
        guard hold(server) else { close(server); return (.missed, nil) }
        defer { watch.follow(-1); release(server) }
        guard watch.follow(server) else { return (.served, nil) }
        let body = request.body(for: health.model)
        guard Self.write(head.forward(to: member, length: body.count).data + HTTPHead.end, to: server), Self.write(body, to: server) else {
            return watch.isGone ? (.served, nil) : (.lost(.unreachable), nil)
        }
        var first = Data()
        while first.range(of: HTTPHead.end) == nil, first.count < 1 << 16, let more = Self.read(server) { first += more }
        guard let status = String(decoding: first.prefix(12), as: UTF8.self).firstMatch(of: /^HTTP\/1\.\d (\d{3})/).flatMap({ Int($0.1) }) else {
            return watch.isGone ? (.served, nil) : (.lost(.unreachable), nil)
        }
        told(first)
        if status >= 400 {
            Self.limit(server, seconds: 5)
            while first.count < 1 << 20, Wire.answer(in: first, isOver: false) == nil, let more = Self.read(server) { first += more }
            switch status {
            case 401, 403: return (.lost(.refusedKey), first)
            case 502, 503: return (.lost(.noModel), first)
            case 404, 408, 429, 500...: return (.missed, first)
            // Longer than guessed: a computer with more context may take it.
            case 400, 413: if String(decoding: first, as: UTF8.self).lowercased().contains("context") { return (.missed, first) }
            default: break
            }
        }
        // From here on the client has part of the answer, and nobody else can take over.
        guard Self.write(first, to: client) else { watch.leave(); return (.served, nil) }
        while let more = Self.read(server) { told(more); guard Self.write(more, to: client) else { watch.leave(); break } }
        return (.served, nil)
    }

    static func connectHere(_ port: Int) -> Int32? {
        let server = socket(AF_INET, SOCK_STREAM, 0)
        guard server >= 0 else { return nil }
        prepare(server)
        guard withAddress(INADDR_LOOPBACK, port, { connect(server, $0, $1) }) == 0 else { close(server); return nil }
        return server
    }

    private static func models(_ all: [(name: String, context: Int?)]) -> String {
        let list = all.map { one in
            let size = one.context.map { #","context_length":\#($0),"max_model_len":\#($0)"# } ?? ""
            return #"{"id":"\#(one.name)","object":"model","created":0,"owned_by":"kanonotan"\#(size)}"#
        }
        return #"{"object":"list","data":[\#(list.joined(separator: ","))]}"#
    }
}
