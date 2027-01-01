import CryptoKit
import Foundation
import Security
import Synchronization

/// What a Mac with Kanonotan tells another one of itself, once. Its certificate is no secret.
public struct SwarmPeer: Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    /// Where the others find it: its address first, then the other ones it has.
    public var addresses: [String]
    public var port: Int
    public var certificate: String

    public init(id: UUID, name: String, addresses: [String], port: Int, certificate: String) {
        (self.id, self.name, self.addresses, self.port, self.certificate) = (id, name, addresses, port, certificate)
    }

    /// Anything else could not be used, or would be a mistake to keep.
    var isSound: Bool {
        (1...65_535).contains(port) && !name.isEmpty && name.count <= 200 && addresses.count <= 32 && addresses.allSatisfy { Node.place(in: $0)?.host == $0 }
            && certificate.utf8.count <= 20_000 && Node.isCertificate(certificate)
    }
}

/// Two Macs learn to trust each other from a code that one shows and the user types on the other.
/// The code has 80 bits of chance, so that what it encrypts cannot be read by trying all of them, and serves once.
public enum Pairing {
    public static let port = 8011
    static let path = "/kanonotan/pair"
    /// Without those that look alike.
    private static let letters = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
    private static let length = 16

    public enum Failure: Error, Hashable, Sendable {
        /// Nobody shows a code at this address.
        case unreachable
        /// Another code, or one that is over.
        case wrongCode
        /// In the words of the other Mac.
        case refused(String)
    }

    /// Why a Mac refuses another one.
    public static let isItself = "it is the same Mac", hasOthers = "both are in a swarm"

    struct Question: Codable { let peer: SwarmPeer, secret: String; var others: [UUID] = [] }
    struct Answer: Codable { var peer: SwarmPeer?, problem: String? }

    public static func newCode() throws -> String {
        var bytes = [UInt8](repeating: 0, count: length)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else { throw TokenStore.Failure(status: status) }
        // 256 is a multiple of 32: each letter is as likely as the others.
        let code = bytes.map { String(letters[Int($0) % letters.count]) }
        return stride(from: 0, to: length, by: 4).map { code[$0..<($0 + 4)].joined() }.joined(separator: "-")
    }

    /// As typed: in small letters, with spaces or without dashes. Nil if it cannot be one.
    public static func code(in text: String) -> String? {
        let plain = text.uppercased().filter { $0 != "-" && !$0.isWhitespace }
        return plain.count == length && plain.allSatisfy(letters.contains) ? plain : nil
    }

    static func newSecret() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else { throw TokenStore.Failure(status: status) }
        return "ks-" + bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func key(_ code: String, _ use: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data((Self.code(in: code) ?? "").utf8)), salt: Data("Kanonotan pairing 1".utf8), info: Data(use.utf8), outputByteCount: 32)
    }

    static func seal(_ value: some Encodable, _ code: String, _ use: String, after: Data = Data()) throws -> Data {
        try ChaChaPoly.seal(JSONEncoder().encode(value), using: key(code, use), authenticating: Data(SHA256.hash(data: after))).combined
    }

    static func open<Value: Decodable>(_ data: Data, as: Value.Type, _ code: String, _ use: String, after: Data = Data()) -> Value? {
        guard let box = try? ChaChaPoly.SealedBox(combined: data), let plain = try? ChaChaPoly.open(box, using: key(code, use), authenticating: Data(SHA256.hash(data: after))) else { return nil }
        return try? JSONDecoder().decode(Value.self, from: plain)
    }

    /// Asks the Mac that shows `code`. Returns what it tells of itself, and the secret that the two now share.
    public static func join(_ host: String, port: Int = port, code: String, as own: SwarmPeer, with others: [UUID] = []) async throws -> (peer: SwarmPeer, secret: String) {
        let secret = try newSecret(), sealed = try seal(Question(peer: own, secret: secret, others: others), code, "question")
        let member = Fleet.Member(Node(name: "", host: host, port: port), key: nil)
        let got = await withCheckedContinuation { done in
            Thread.detachNewThread { done.resume(returning: Wire.ask(path, sealed, of: member, seconds: 30)) }
        }
        guard let got else { throw Failure.unreachable }
        guard got.status == 200 else { throw got.status == 403 ? Failure.wrongCode : Failure.unreachable }
        // Nobody without the code can answer, nor repeat the answer to another question.
        guard let answer = open(got.body, as: Answer.self, code, "answer", after: sealed) else { throw Failure.wrongCode }
        guard let peer = answer.peer, peer.isSound else { throw Failure.refused(answer.problem ?? "") }
        return (peer, secret)
    }

    /// Shows a code and waits for the Mac where it is typed.
    public final class Host: Sendable {
        public let code: String
        private let state = Mutex((isUsed: false, tries: 0))
        private let accept: @Sendable (SwarmPeer, [UUID], String, String) async -> Result<SwarmPeer, Failure>
        private let relay = Mutex<Relay?>(nil)

        /// `accept` gets the other Mac, those it knows already, the secret and the address it came from, and returns what this one tells of itself.
        public init(port: Int = port, accept: @escaping @Sendable (SwarmPeer, [UUID], String, String) async -> Result<SwarmPeer, Failure>) throws {
            code = try Pairing.newCode()
            self.accept = accept
            let new = try Relay(port: port, reach: .pairing(self), target: 0)
            relay.withLock { $0 = new }
        }

        public func stop() { relay.withLock { $0.take() }?.stop() }

        /// From the thread of the connection. Nil for who does not have the code.
        func answer(_ sealed: Data, from address: String) -> Data? {
            let mayTry = state.withLock { state in
                state.tries += 1
                return !state.isUsed && state.tries <= 10_000
            }
            guard mayTry, let question = Pairing.open(sealed, as: Question.self, code, "question"), question.peer.isSound, question.secret.count >= 32,
                  state.withLock({ state in defer { state.isUsed = true }; return !state.isUsed }) else { return nil }
            let answer = switch Blocking.run({ [accept] in await accept(question.peer, question.others, question.secret, address) }) {
            case .success(let peer): Answer(peer: peer)
            case .failure(.refused(let why)): Answer(problem: why)
            case .failure: Answer(problem: "")
            }
            // It still serves for the right Mac.
            if answer.peer == nil { state.withLock { $0.isUsed = false } }
            return try? Pairing.seal(answer, code, "answer", after: sealed)
        }
    }
}

/// For the threads of the connections, which may wait.
enum Blocking {
    static func run<Value: Sendable>(_ work: @escaping @Sendable () async -> Value) -> Value {
        let kept = Kept<Value>()
        Task.detached {
            let value = await work()
            kept.value.withLock { $0 = value }
            kept.isDone.signal()
        }
        while true {
            kept.isDone.wait()
            if let value = kept.value.withLock({ $0 }) { return value }
        }
    }

    private final class Kept<Value: Sendable>: Sendable {
        let isDone = DispatchSemaphore(value: 0)
        let value = Mutex<Value?>(nil)
    }
}
