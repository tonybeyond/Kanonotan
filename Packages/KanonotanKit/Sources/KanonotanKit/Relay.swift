import Darwin
import Foundation
import Network
import Synchronization

/// Passes HTTP requests on to the server of this Mac, byte for byte, one per connection as Splash wants it.
public final class Relay: Sendable {
    public enum Reach: Sendable {
        /// As the server itself.
        case thisMac
        /// The same, for a server that would answer any web page open on this Mac.
        case guarded
        /// The private networks of this Mac, for who has the key, and nothing but the API.
        /// Encrypted where there is an identity to show. An empty key is for nobody; the Macs of the swarm have their own.
        case network(key: String, identity: ServerIdentity? = nil, swarm: SwarmGate? = nil)
        /// The private networks, for the Mac where a code is typed.
        case pairing(Pairing.Host)
        /// The apps of this Mac, for all the computers of the fleet.
        case fleet(Fleet)
    }

    public struct Failure: Error, LocalizedError {
        let port: Int, reason: String
        public var errorDescription: String? { "error: cannot listen on port \(port): \(reason)" }
    }

    private struct State { var open: Set<Int32> = [], isStopped = false, refusal: String? }

    private static let headLimit = 1 << 16, connectionLimit = 128
    private let port: Int
    /// Below zero where `door` listens instead.
    private let listener: Int32
    private let door = Mutex<SecureDoor?>(nil)
    private let hasLeft = DispatchSemaphore(value: 0)
    private let reach: Reach
    private let target: Mutex<Int>
    private let recorder: TextRecorder?
    private let state = Mutex(State())

    /// Listens until `stop`.
    public init(port: Int, reach: Reach, target: Int, recorder: TextRecorder? = nil) throws {
        (self.reach, self.recorder, self.port) = (reach, recorder, port)
        self.target = Mutex(target)
        // Encrypted or not, by the same door: after a plain listener, the system refuses it the port for 30 seconds.
        let network: (isIt: Bool, identity: ServerIdentity?) = switch reach {
        case .network(_, let identity, _): (true, identity)
        case .pairing: (true, nil)
        default: (false, nil)
        }
        if network.isIt {
            let identity = network.identity
            listener = -1
            // The system would wait for the port instead of refusing it.
            guard Self.soon({ Self.isFree(port, on: INADDR_ANY) }) else { throw Failure(port: port, reason: String(cString: strerror(EADDRINUSE))) }
            var problem: (any Error)?
            // The look just taken can itself be held for an instant, by a program being started.
            let isOpen = Self.soon {
                do {
                    let new = try SecureDoor(port: port, identity: identity, enter: { [self] in enter($0) }, serve: { [self] in serveAndRelease($0, from: $1) }, giveUp: { [self] in release($0) })
                    door.withLock { $0 = new }
                    return true
                } catch {
                    problem = error
                    errno = if case NWError.posix(let code) = error { code.rawValue } else { 0 }
                    return false
                }
            }
            guard isOpen else { throw Failure(port: port, reason: problem?.localizedDescription ?? "") }
            return
        }
        listener = socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { throw Failure(port: port, reason: String(cString: strerror(errno))) }
        // For a port just left; one that another program listens to stays refused.
        Self.set(listener, SOL_SOCKET, SO_REUSEADDR, 1)
        _ = fcntl(listener, F_SETFD, FD_CLOEXEC)
        let own = listener
        guard Self.soon({ Self.withAddress(INADDR_LOOPBACK, port) { bind(own, $0, $1) } == 0 }), listen(listener, SOMAXCONN) == 0 else {
            let reason = String(cString: strerror(errno))
            close(listener)
            throw Failure(port: port, reason: reason)
        }
        Thread.detachNewThread { [self] in
            accept()
            close(listener)
            hasLeft.signal()
        }
    }

    /// The apps of this Mac then get these words, and nothing else. Nil lets them in again.
    public func refuse(with words: String?) { state.withLock { $0.refusal = words } }

    /// The port the requests go on to.
    public func aim(at port: Int) { target.withLock { $0 = port } }

    /// Ends the requests that run, too. The port is free again when it returns.
    public func stop() {
        let isFirst = state.withLock { state in
            guard !state.isStopped else { return false }
            state.isStopped = true
            // Wakes their threads; each closes what it opened.
            for one in state.open { shutdown(one, SHUT_RDWR) }
            return true
        }
        guard isFirst else { return }
        if let door = door.withLock({ $0.take() }) { return door.stop() }
        // A last connection wakes the thread that waits for them, which closes the listener itself: nobody else then uses its descriptor.
        let last = socket(AF_INET, SOCK_STREAM, 0)
        _ = Self.withAddress(INADDR_LOOPBACK, port) { connect(last, $0, $1) }
        _ = hasLeft.wait(timeout: .now() + 3)
        close(last)
    }

    /// The first port from `port` on where nothing listens, on this Mac alone.
    static func freePort(from port: Int, except taken: Set<Int> = []) -> Int? {
        (port...min(port + 50, 65_535)).first { candidate in
            !taken.contains(candidate) && isFree(candidate, on: INADDR_LOOPBACK)
        }
    }

    /// A program being started holds for an instant all that this one has open, a port just left included.
    static func soon(_ isDone: () -> Bool) -> Bool {
        for _ in 0..<15 {
            if isDone() { return true }
            guard errno == EADDRINUSE else { return false }
            usleep(20_000)
        }
        return isDone()
    }

    private static func isFree(_ port: Int, on address: UInt32) -> Bool {
        let probe = socket(AF_INET, SOCK_STREAM, 0)
        set(probe, SOL_SOCKET, SO_REUSEADDR, 1)
        let isFree = withAddress(address, port) { bind(probe, $0, $1) } == 0, reason = errno
        close(probe)
        errno = reason
        return isFree
    }

    private func accept() {
        while true {
            var peer = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(listener, $0, &size) } }
            if client < 0 {
                let problem = errno
                if state.withLock({ $0.isStopped }) { return }
                if problem != EINTR, problem != ECONNABORTED { sleep(1) }
                continue
            }
            if state.withLock({ $0.isStopped }) { close(client); return }
            let address = UInt32(bigEndian: peer.sin_addr.s_addr)
            guard hold(client) else { close(client); continue }
            Self.prepare(client)
            Thread.detachNewThread { [self] in serveAndRelease(client, from: address) }
        }
    }

    /// For one who comes through the door.
    private func enter(_ address: UInt32) -> (relay: Int32, door: Int32)? {
        guard Self.isPrivate(address) else { return nil }
        var ends: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { return nil }
        for end in ends { Self.prepare(end) }
        guard hold(ends[0]) else { for end in ends { close(end) }; return nil }
        return (ends[0], ends[1])
    }

    private func serveAndRelease(_ client: Int32, from address: UInt32) {
        serve(client, from: address)
        release(client)
    }

    private var isNetwork: Bool { if case .network = reach { true } else { false } }

    func hold(_ descriptor: Int32) -> Bool {
        state.withLock { !$0.isStopped && $0.open.count < Self.connectionLimit && $0.open.insert(descriptor).inserted }
    }

    /// Closed under the lock, or `stop` could shut down a descriptor given to another file meanwhile.
    func release(_ descriptor: Int32) {
        state.withLock { $0.open.remove(descriptor); close(descriptor) }
    }

    private func serve(_ client: Int32, from address: UInt32) {
        // A client that says nothing does not hold a thread for ever.
        Self.limit(client, seconds: 15)
        var data = Data()
        let clock = ContinuousClock(), end = clock.now + .seconds(15)
        var found = data.range(of: HTTPHead.end)
        while found == nil {
            guard data.count < Self.headLimit, clock.now < end, let more = Self.read(client) else { return }
            data += more
            found = data.range(of: HTTPHead.end)
        }
        guard let found, var head = HTTPHead(data[..<found.lowerBound]) else { return Self.refuse(client, 400, "this is not an HTTP request") }
        if case .pairing(let host) = reach {
            guard let body = Self.body(head, Data(data[found.upperBound...]), of: client, limit: 1 << 16), head.path == Pairing.path else { return Self.refuse(client, 404, "only the Mac that was given the code may ask") }
            guard let answer = host.answer(body, from: Self.text(of: address)) else { return Self.refuse(client, 403, "wrong code") }
            return Self.answer(client, 200, data: answer)
        }
        if case .network(let key, _, let swarm) = reach {
            let member = swarm?.member(head)
            guard member != nil || head.hasKey(key) else { return Self.refuse(client, 401, "invalid or missing API key") }
            if let swarm, let member, head.path == SwarmGate.path {
                guard let body = Self.body(head, Data(data[found.upperBound...]), of: client, limit: SwarmGate.bodyLimit), let reply = swarm.reply(to: body, of: member) else { return Self.refuse(client, 400, "this is not a message of a swarm") }
                return Self.answer(client, 200, data: reply)
            }
            if let refusal = swarm?.refusal(of: member) { return Self.refuse(client, 403, refusal) }
            guard head.isAPI else { return Self.refuse(client, 404, "only the API, under /v1/, is open to the network") }
            head.enter()
        }
        if !isNetwork, let refusal = state.withLock({ $0.refusal }) { return Self.refuse(client, 403, refusal) }
        if case .guarded = reach {
            guard head.isFromThisMac else { return Self.refuse(client, 403, "only the apps of this Mac may use this server") }
            head.closeAfter()
        }
        if case .fleet(let fleet) = reach {
            guard head.isFromThisMac else { return Self.refuse(client, 403, "only the apps of this Mac may use this server") }
            return route(client, head, Data(data[found.upperBound...]), by: fleet)
        }
        let server = socket(AF_INET, SOCK_STREAM, 0)
        guard server >= 0 else { return Self.refuse(client, 503, "this Mac has too many connections") }
        guard hold(server) else { close(server); return Self.refuse(client, 503, "too many requests at once") }
        defer { release(server) }
        Self.prepare(server)
        guard Self.withAddress(INADDR_LOOPBACK, target.withLock({ $0 }), { connect(server, $0, $1) }) == 0 else {
            return Self.refuse(client, 503, "no model is running in Kanonotan")
        }
        Self.limit(client, seconds: 0)
        let record = recorder?.begin(head, from: isNetwork ? Self.text(of: address) : nil)
        defer { record.map { recorder?.end($0) } }
        let body = Data(data[found.upperBound...])
        guard Self.write(head.data + HTTPHead.end, to: server), Self.write(body, to: server) else { return }
        if let record { recorder?.sent(body, record) }

        let isSent = DispatchSemaphore(value: 0)
        Thread.detachNewThread { [recorder] in
            while let more = Self.read(client) {
                guard Self.write(more, to: server) else { break }
                if let record { recorder?.sent(more, record) }
            }
            // The server then knows, as from the client itself, that nobody waits for the answer.
            shutdown(server, SHUT_WR)
            isSent.signal()
        }
        while let more = Self.read(server) {
            guard Self.write(more, to: client) else { break }
            if let record { recorder?.received(more, record) }
        }
        shutdown(server, SHUT_RDWR)
        shutdown(client, SHUT_WR)
        // Time to read the end of the answer; then the other thread is woken.
        if isSent.wait(timeout: .now() + 2) == .timedOut {
            shutdown(client, SHUT_RDWR)
            isSent.wait()
        }
    }

    // MARK: Sockets

    /// Those of a home, an office or a private tunnel; never the Internet.
    static func isPrivate(_ address: UInt32) -> Bool {
        let first = address >> 24, second = address >> 16 & 255
        return switch first {
        case 10, 127: true
        case 172: (16...31).contains(second)
        case 192: second == 168
        case 169: second == 254
        // Shared addresses, which private networks such as NetBird and Tailscale use.
        case 100: (64...127).contains(second)
        default: false
        }
    }

    private static func text(of address: UInt32) -> String { [24, 16, 8, 0].map { String(address >> $0 & 255) }.joined(separator: ".") }

    /// The addresses other computers may reach this Mac at, its usual network first.
    public static func addresses() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var found: [(name: String, address: String)] = []
        for one in sequence(first: list, next: { $0?.pointee.ifa_next }).compactMap({ $0?.pointee }) {
            guard let raw = one.ifa_addr, raw.pointee.sa_family == UInt8(AF_INET), one.ifa_flags & UInt32(IFF_UP) != 0, one.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            let number = raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            guard isPrivate(number), number >> 16 != 169 << 8 | 254 else { continue }
            let name = String(cString: one.ifa_name)
            // Those of virtual machines lead nowhere else.
            if name.hasPrefix("bridge") || name.hasPrefix("vmenet") { continue }
            found.append((name, text(of: number)))
        }
        return found.sorted { ($0.name.hasPrefix("en") ? 0 : 1, $0.name) < ($1.name.hasPrefix("en") ? 0 : 1, $1.name) }.map(\.address)
    }

    static func withAddress(_ address: UInt32, _ port: Int, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var full = sockaddr_in()
        full.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        full.sin_family = sa_family_t(AF_INET)
        full.sin_port = in_port_t(clamping: port).bigEndian
        full.sin_addr.s_addr = address.bigEndian
        return withUnsafePointer(to: &full) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    }

    private static func set(_ descriptor: Int32, _ level: Int32, _ option: Int32, _ value: Int32) {
        var value = value
        setsockopt(descriptor, level, option, &value, socklen_t(MemoryLayout<Int32>.size))
    }

    static func prepare(_ descriptor: Int32) {
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        set(descriptor, SOL_SOCKET, SO_NOSIGPIPE, 1)
        set(descriptor, IPPROTO_TCP, TCP_NODELAY, 1)
        // A computer that left the network does not say so.
        set(descriptor, SOL_SOCKET, SO_KEEPALIVE, 1)
        set(descriptor, IPPROTO_TCP, TCP_KEEPALIVE, 60)
    }

    static func limit(_ descriptor: Int32, seconds: Int) {
        var time = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &time, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Waits for what `event` names, for half a second at most. Between two local sockets the system now and then forgets to
    /// wake who waits, the end of the other one above all (14 times in 200,000 on macOS 27): who waits looks again by itself.
    private static func pause(_ descriptor: Int32, _ event: Int32) {
        var one = pollfd(fd: descriptor, events: Int16(event), revents: 0)
        _ = poll(&one, 1, 500)
    }

    /// Nil at the end, or once `limit` is over.
    static func read(_ descriptor: Int32) -> Data? {
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        var time = timeval(), size = socklen_t(MemoryLayout<timeval>.size)
        getsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &time, &size)
        let end = time.tv_sec > 0 ? ContinuousClock.now + .seconds(time.tv_sec) : nil
        while true {
            let count = recv(descriptor, &buffer, buffer.count, MSG_DONTWAIT)
            if count > 0 { return Data(buffer[..<count]) }
            if count == 0 { return nil }
            switch errno {
            case EINTR: continue
            case EAGAIN:
                if let end, ContinuousClock.now >= end { return nil }
                pause(descriptor, POLLIN)
            default: return nil
            }
        }
    }

    static func write(_ data: Data, to descriptor: Int32) -> Bool {
        data.withUnsafeBytes { bytes in
            var done = 0
            while done < bytes.count {
                let count = send(descriptor, bytes.baseAddress! + done, bytes.count - done, MSG_DONTWAIT)
                if count > 0 { done += count; continue }
                switch errno {
                case EINTR: continue
                case EAGAIN: pause(descriptor, POLLOUT)
                case ENOBUFS: usleep(1_000)
                default: return false
                }
            }
            return true
        }
    }

    /// The whole body of a message, never a part of it.
    private static func body(_ head: HTTPHead, _ start: Data, of client: Int32, limit: Int) -> Data? {
        guard head.method == "POST", head.values("transfer-encoding").isEmpty, let length = head.values("content-length").first.flatMap({ Int($0) }), (0...limit).contains(length) else { return nil }
        var body = start
        let end = ContinuousClock.now + .seconds(20)
        while body.count < length { guard ContinuousClock.now < end, let more = read(client) else { return nil }; body += more }
        return body.prefix(length)
    }

    /// In the words of both APIs.
    static func refuse(_ client: Int32, _ status: Int, _ message: String) { answer(client, status, problem(message)) }

    static func problem(_ message: String) -> String {
        // The name of a computer may hold a quote.
        let words = (try? JSONEncoder().encode(message)).map { String(decoding: $0, as: UTF8.self).replacing("\\/", with: "/") } ?? "\"\""
        return #"{"type":"error","error":{"type":"kanonotan","message":\#(words)}}"#
    }

    static func whole(_ status: Int, _ body: String) -> Data { whole(status, Data(body.utf8)) }

    private static func whole(_ status: Int, _ body: Data) -> Data {
        let names = [200: "OK", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 411: "Length Required", 413: "Content Too Large", 503: "Service Unavailable"]
        let head = "HTTP/1.1 \(status) \(names[status] ?? "Error")\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n"
            + (status == 503 ? "Retry-After: 2\r\n" : "") + "Connection: close\r\n\r\n"
        return Data(head.utf8) + body
    }

    static func answer(_ client: Int32, _ status: Int, _ body: String) { answer(client, status, data: Data(body.utf8)) }

    private static func answer(_ client: Int32, _ status: Int, data: Data) {
        guard write(whole(status, data), to: client) else { return }
        // Closed with bytes unread, the connection would lose the answer.
        shutdown(client, SHUT_WR)
        limit(client, seconds: 1)
        let end = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < end, read(client) != nil {}
    }
}

/// The first lines of a request, kept as they came.
struct HTTPHead: Sendable {
    static let end = Data("\r\n\r\n".utf8)

    private(set) var lines: [String]
    let method: String
    let path: String

    init?(_ data: Data) {
        // Any other byte than ASCII survives in neither names nor values, and a lone line end could hide a header from one of the two readers.
        guard let text = String(data: data, encoding: .isoLatin1) else { return nil }
        lines = text.components(separatedBy: "\r\n")
        guard !lines.contains(where: { $0.contains { $0 == "\n" || $0 == "\r" || $0 == "\r\n" || $0 == "\0" } }) else { return nil }
        let words = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard words.count == 3, words[2].hasPrefix("HTTP/1."), words[1].hasPrefix("/"),
              lines.dropFirst().allSatisfy({ Self.name(of: $0) != nil }) else { return nil }
        method = String(words[0])
        path = String(words[1].prefix { $0 != "?" })
    }

    var data: Data { lines.joined(separator: "\r\n").data(using: .isoLatin1) ?? Data() }

    private static func name(of line: String) -> String? {
        guard let colon = line.firstIndex(of: ":"), colon > line.startIndex, !line[..<colon].contains(where: \.isWhitespace) else { return nil }
        return line[..<colon].lowercased()
    }

    func values(_ name: String) -> [String] {
        lines.dropFirst().filter { Self.name(of: $0) == name }.map { $0.drop { $0 != ":" }.dropFirst().trimmingCharacters(in: .whitespaces) }
    }

    /// As Splash itself has it: every key that is given must be the right one.
    func hasKey(_ key: String) -> Bool {
        let given = values("x-api-key") + values("authorization").map { $0.lowercased().hasPrefix("bearer ") ? String($0.dropFirst(7)) : "" }
        return !key.isEmpty && !given.isEmpty && given.allSatisfy { Self.same($0, key) }
    }

    /// In a time that does not tell how much of it is right.
    private static func same(_ a: String, _ b: String) -> Bool {
        let a = Array(a.utf8), b = Array(b.utf8)
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(0) { $0 | $1.0 ^ $1.1 } == 0
    }

    var isAPI: Bool { path.hasPrefix("/v1/") && !path.contains("..") && !path.contains("%") && !path.contains("//") }

    /// Whether it asks for this Mac by one of its own names, and for no page of another site.
    var isFromThisMac: Bool {
        let names: Set<String> = ["127.0.0.1", "localhost", ServeSettings.virtualMachineHost]
        func isOwn(_ address: String) -> Bool { names.contains(address.replacing(/:\d+$/, with: "").lowercased()) }
        let hosts = values("host")
        return hosts.count == 1 && hosts.allSatisfy(isOwn) && values("origin").allSatisfy { origin in
            origin.firstMatch(of: /^https?:\/\/([^\/]+)$/).map { isOwn(String($0.1)) } ?? false
        }
    }

    /// One request per connection: the next one is looked at, too.
    mutating func closeAfter() { lines = [lines[0], "Connection: close"] + lines.dropFirst().filter { !["connection", "keep-alive"].contains(Self.name(of: $0)) } }

    /// Marks a request that one Kanonotan passes to another.
    static let hop = "x-kanonotan-hop"

    /// For a computer of the fleet: with its key, not the client's, and nothing that tells of the page or the app that asks.
    func forward(to member: Fleet.Member, length: Int) -> HTTPHead {
        let dropped: Set<String> = ["host", "authorization", "x-api-key", "connection", "keep-alive", "content-length", "expect", "origin", "referer", "cookie", Self.hop]
        var new = self
        new.lines = [lines[0], "Host: \(member.host):\(member.port)", "Connection: close", "Content-Length: \(length)", "X-Kanonotan-Hop: 1"]
            + (member.key.map { ["Authorization: Bearer \($0)"] } ?? []) + lines.dropFirst().filter { !dropped.contains(Self.name(of: $0) ?? "") }
        return new
    }

    /// The key stays here, and the server knows this Mac by its own name only.
    mutating func enter() {
        lines = [lines[0], "Host: 127.0.0.1"] + lines.dropFirst().filter { !["host", "authorization", "x-api-key"].contains(Self.name(of: $0)) }
    }
}
