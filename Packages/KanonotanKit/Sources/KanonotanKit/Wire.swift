import Foundation
import Network
import Security
import Synchronization

/// Connections to the other computers, each given as a plain socket of this process.
enum Wire {
    /// The end to read and write, or nil when the computer does not answer. Whoever gets it closes it.
    static func open(_ member: Fleet.Member, seconds: Int = 5, context: NWParameters.PrivacyContext? = nil) -> Int32? {
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: member.port)) else { return nil }
        let tcp = NWProtocolTCP.Options()
        // A computer that is switched off does not say so; a request must not wait for it for minutes.
        (tcp.noDelay, tcp.enableKeepalive, tcp.keepaliveIdle, tcp.keepaliveInterval, tcp.keepaliveCount) = (true, true, 20, 10, 3)
        var tls: NWProtocolTLS.Options?
        if let certificate = member.certificate {
            guard let anchor = authority(certificate) else { return nil }
            let options = NWProtocolTLS.Options()
            sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, .TLSv12)
            sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, trust, done in
                let trust = sec_trust_copy_ref(trust).takeRetainedValue()
                SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, member.host as CFString))
                // That one authority, and none of the system's.
                SecTrustSetAnchorCertificates(trust, [anchor.value] as CFArray)
                SecTrustSetAnchorCertificatesOnly(trust, true)
                done(SecTrustEvaluateWithError(trust, nil))
            }, DispatchQueue(label: "Kanonotan.Wire.trust"))
            tls = options
        }
        let parameters = NWParameters(tls: tls, tcp: tcp)
        // These computers are on the networks of this Mac; the proxies of the system are for the others.
        parameters.preferNoProxies = true
        if let context { parameters.setPrivacyContext(context) }
        let connection = NWConnection(host: NWEndpoint.Host(member.host), port: port, using: parameters)
        guard SecureDoor.greet(connection, seconds: seconds), tls != nil || isPrivate(connection) && isDirect(connection) else { connection.cancel(); return nil }
        var ends: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { connection.cancel(); return nil }
        for end in ends { Relay.prepare(end) }
        let door = ends[1]
        Thread.detachNewThread { SecureDoor.carry(connection, door, untilLeft: true) }
        return ends[0]
    }

    /// In clear, neither a key nor a text leaves the private networks.
    private static func isPrivate(_ connection: NWConnection) -> Bool {
        guard case .hostPort(let host, _) = connection.currentPath?.remoteEndpoint else { return false }
        switch host {
        case .ipv4(let address): return Relay.isPrivate(address.rawValue.reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        case .ipv6(let address):
            if let inner = address.asIPv4 { return Relay.isPrivate(inner.rawValue.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }) }
            // fc00::/7
            return address.isLoopback || address.isLinkLocal || address.rawValue.first.map { $0 & 0xFE == 0xFC } ?? false
        default: return false
        }
    }

    /// Through a proxy, the address seen is that of the proxy, and says nothing of where the text goes.
    private static func isDirect(_ connection: NWConnection) -> Bool {
        let isTold = DispatchSemaphore(value: 0), usedProxy = Mutex(true)
        connection.requestEstablishmentReport(queue: DispatchQueue(label: "Kanonotan.Wire.report")) { report in
            usedProxy.withLock { $0 = report?.usedProxy ?? true }
            isTold.signal()
        }
        return isTold.wait(timeout: .now() + 2) == .success && !usedProxy.withLock { $0 }
    }

    private struct Anchor: @unchecked Sendable { let value: SecCertificate }

    private static func authority(_ pem: String) -> Anchor? {
        let lines = pem.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
        return Data(base64Encoded: lines, options: .ignoreUnknownCharacters).flatMap { SecCertificateCreateWithData(nil, $0 as CFData) }.map(Anchor.init)
    }

    static func isAuthority(_ pem: String) -> Bool { authority(pem) != nil }

    /// Nil when the computer does not answer.
    static func get(_ path: String, from member: Fleet.Member) -> (status: Int, body: Data)? { ask(path, nil, of: member, seconds: 8) }

    /// With a body, a `POST`.
    static func ask(_ path: String, _ body: Data?, of member: Fleet.Member, seconds: Int) -> (status: Int, body: Data)? {
        guard let server = open(member) else { return nil }
        defer { close(server) }
        Relay.limit(server, seconds: seconds)
        let key = member.key.map { "Authorization: Bearer \($0)\r\n" } ?? ""
        let content = body.map { "Content-Type: application/json\r\nContent-Length: \($0.count)\r\n" } ?? ""
        let head = "\(body == nil ? "GET" : "POST") \(path) HTTP/1.1\r\nHost: \(member.host):\(member.port)\r\n\(key)\(content)Accept: application/json\r\nConnection: close\r\n\r\n"
        guard Relay.write(Data(head.utf8) + (body ?? Data()), to: server) else { return nil }
        var all = Data()
        let end = ContinuousClock.now + .seconds(seconds)
        while all.count < 8_000_000, ContinuousClock.now < end, let more = Relay.read(server) {
            all += more
            if let whole = answer(in: all, isOver: false) { return whole }
        }
        return answer(in: all, isOver: true)
    }

    /// Nil until the whole answer is there.
    static func answer(in all: Data, isOver: Bool) -> (status: Int, body: Data)? {
        guard let end = all.range(of: HTTPHead.end) else { return nil }
        // The two bytes that end a line are one character for Swift.
        let head = String(decoding: all[..<end.lowerBound], as: UTF8.self).lowercased().replacing("\r\n", with: "\n")
        guard let status = head.firstMatch(of: /^http\/1\.\d (\d{3})/).flatMap({ Int($0.1) }) else { return nil }
        let body = Data(all[end.upperBound...])
        if head.contains(/\ntransfer-encoding: *chunked/) { return pieces(body).map { (status, $0) } }
        if let length = head.firstMatch(of: /\ncontent-length: *(\d+)/).flatMap({ Int($0.1) }) { return body.count >= length ? (status, body.prefix(length)) : nil }
        return isOver ? (status, body) : nil
    }

    private static func pieces(_ body: Data) -> Data? {
        var rest = body[...], whole = Data()
        while let line = rest.range(of: Data("\r\n".utf8)) {
            guard let size = Int(String(decoding: rest[..<line.lowerBound], as: UTF8.self).prefix { $0 != ";" }, radix: 16), size >= 0, size <= body.count else { return nil }
            if size == 0 { return whole }
            guard rest.endIndex - line.upperBound >= size + 2 else { return nil }
            whole += rest[line.upperBound..<(line.upperBound + size)]
            rest = rest[(line.upperBound + size + 2)...]
        }
        return nil
    }
}
