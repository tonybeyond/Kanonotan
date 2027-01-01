import Foundation
import Network
import Security

/// Listens for connections from the network, encrypted where there is an identity, and gives each to the relay as a plain socket of this process.
final class SecureDoor: Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "Kanonotan.SecureDoor")
    private let hasLeft = DispatchSemaphore(value: 0)

    /// `enter` gets the address of who comes. It returns the relay's end of the socket, or nil to send them away; `serve` then works on it, in a thread of its own.
    init(port: Int, identity: ServerIdentity?, enter: @escaping @Sendable (UInt32) -> (relay: Int32, door: Int32)?, serve: @escaping @Sendable (Int32, UInt32) -> Void, giveUp: @escaping @Sendable (Int32) -> Void) throws {
        let tcp = NWProtocolTCP.Options()
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { throw CocoaError(.coderInvalidValue) }
        // Never in clear for want of a usable identity.
        let tls = try identity.map { identity in
            guard let own = sec_identity_create(identity.value) else { throw CocoaError(.coderInvalidValue) }
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, own)
            sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
            sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
            return tls
        }
        (tcp.noDelay, tcp.enableKeepalive, tcp.keepaliveIdle) = (true, true, 60)
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        listener = try NWListener(using: parameters, on: port)

        let isSettled = DispatchSemaphore(value: 0), problem = Box<NWError>()
        listener.stateUpdateHandler = { [hasLeft] state in
            switch state {
            case .ready: isSettled.signal()
            case .failed(let error), .waiting(let error): problem.value = error; isSettled.signal()
            case .cancelled: hasLeft.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { connection in
            guard case .hostPort(.ipv4(let address), _) = connection.endpoint, case let peer = address.rawValue.reduce(UInt32(0), { $0 << 8 | UInt32($1) }), let ends = enter(peer) else { return connection.cancel() }
            Thread.detachNewThread {
                if Self.greet(connection) {
                    Thread.detachNewThread { Self.carry(connection, ends.door) }
                    serve(ends.relay, peer)
                } else {
                    connection.cancel()
                    close(ends.door)
                    giveUp(ends.relay)
                }
            }
        }
        listener.start(queue: queue)
        let isLate = isSettled.wait(timeout: .now() + 5) == .timedOut
        if isLate || problem.value != nil {
            listener.cancel()
            throw problem.value ?? NWError.posix(.ETIMEDOUT)
        }
    }

    /// The port is free again when it returns.
    func stop() {
        listener.cancel()
        _ = hasLeft.wait(timeout: .now() + 3)
    }

    /// False when who comes does not agree on the encryption, if there is one, or takes too long.
    static func greet(_ connection: NWConnection, seconds: Int = 15) -> Bool {
        let isSettled = DispatchSemaphore(value: 0), isReady = Box<Bool>()
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: isReady.value = true; isSettled.signal()
            case .failed, .cancelled, .waiting: isSettled.signal()
            default: break
            }
        }
        connection.start(queue: DispatchQueue(label: "Kanonotan.SecureDoor.connection"))
        return isSettled.wait(timeout: .now() + .seconds(seconds)) == .success && isReady.value == true
    }

    /// Both ways, until both ends are done; closes `door`.
    /// With `untilLeft`, all ends as soon as `door` is left, even while the other computer takes nothing more.
    static func carry(_ connection: NWConnection, _ door: Int32, untilLeft: Bool = false) {
        let hasRead = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            while let data = receive(connection) {
                guard Relay.write(data, to: door) else { break }
            }
            // The relay then knows that nobody waits for the answer.
            shutdown(door, SHUT_WR)
            hasRead.signal()
        }
        var isOpen = true
        while isOpen, let data = Relay.read(door) { isOpen = send(data, on: connection, while: untilLeft ? door : nil) }
        if isOpen {
            // What was sent still leaves before the connection closes; the other thread is woken.
            connection.cancel()
        } else {
            shutdown(door, SHUT_RDWR)
            connection.forceCancel()
        }
        hasRead.wait()
        close(door)
    }

    /// Nil at the end.
    private static func receive(_ connection: NWConnection) -> Data? {
        let isDone = DispatchSemaphore(value: 0), got = Box<Data>()
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, _, _ in
            got.value = data
            isDone.signal()
        }
        isDone.wait()
        return got.value.flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func send(_ data: Data, on connection: NWConnection, while door: Int32? = nil) -> Bool {
        let isDone = DispatchSemaphore(value: 0), problem = Box<NWError>()
        connection.send(content: data, completion: .contentProcessed { error in
            problem.value = error
            isDone.signal()
        })
        guard let door else { isDone.wait(); return problem.value == nil }
        while isDone.wait(timeout: .now() + 1) == .timedOut {
            // macOS only tells it to who asks for it.
            var one = pollfd(fd: door, events: Int16(POLLHUP), revents: 0)
            if poll(&one, 1, 0) > 0, one.revents & Int16(POLLHUP) != 0 { return false }
        }
        return problem.value == nil
    }
}

/// Filled by a callback before its semaphore is signalled, read after.
private final class Box<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value?
    var value: Value? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
