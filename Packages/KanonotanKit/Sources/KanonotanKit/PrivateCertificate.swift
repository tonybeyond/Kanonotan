import CryptoKit
import Foundation
import Security

/// A certificate with its secret key. Security's objects never change once made.
public struct ServerIdentity: @unchecked Sendable {
    let value: SecIdentity
}

/// The Mac's own certificate authority, for the computers of its private networks only: no company signs certificates for private addresses.
/// Who trusts it trusts it for addresses and `.local` names, never for the name of a site. Limits on addresses would be safer still, but OpenCode refuses certificates that have some.
public struct PrivateAuthority: Sendable {
    private let key: P256.Signing.PrivateKey
    let certificate: Data

    public init(now: Date = .now) throws {
        key = P256.Signing.PrivateKey()
        let id = Self.identifier(key.publicKey)
        certificate = try Self.sign(
            key.publicKey, by: key, from: now.addingTimeInterval(-86_400), days: 3650,
            extensions: [
                DER.extension([0x55, 0x1D, 0x13], isCritical: true, DER.sequence(DER.true)),
                // To sign certificates.
                DER.extension([0x55, 0x1D, 0x0F], isCritical: true, Data([0x03, 0x02, 0x02, 0x04])),
                DER.extension([0x55, 0x1D, 0x0E], DER.tag(0x04, id)),
                DER.extension([0x55, 0x1D, 0x1E], isCritical: true, DER.sequence(DER.tag(0xA0, DER.sequence(DER.tag(0x82, Data("local".utf8)))))),
            ], name: "Kanonotan private authority"
        )
    }

    /// As `stored` gave it; nil if it is anything else.
    public init?(stored: String) {
        let parts = stored.split(separator: " ").compactMap { Data(base64Encoded: String($0)) }
        guard parts.count == 2, let key = try? P256.Signing.PrivateKey(rawRepresentation: parts[0]), let certificate = SecCertificateCreateWithData(nil, parts[1] as CFData),
              let pair = SecCertificateCopyKey(certificate).flatMap({ SecKeyCopyExternalRepresentation($0, nil) as Data? }), pair == key.publicKey.x963Representation else { return nil }
        (self.key, self.certificate) = (key, parts[1])
    }

    /// Holds the secret key: for the keychain only.
    public var stored: String { key.rawRepresentation.base64EncodedString() + " " + certificate.base64EncodedString() }

    /// What the other computers must know; no secret.
    public var pem: String {
        "-----BEGIN CERTIFICATE-----\n" + certificate.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed]) + "\n-----END CERTIFICATE-----"
    }

    /// A certificate for a server at these addresses, with a key of its own that nothing keeps.
    public func identity(addresses: [String], names: [String], now: Date = .now) throws -> ServerIdentity {
        let own = P256.Signing.PrivateKey()
        let places = names.map { DER.tag(0x82, Data($0.utf8)) } + addresses.compactMap { Self.bytes(of: $0).map { DER.tag(0x87, $0) } }
        let data = try Self.sign(
            own.publicKey, by: key, from: now.addingTimeInterval(-86_400), days: 397,
            extensions: [
                DER.extension([0x55, 0x1D, 0x13], isCritical: true, DER.sequence()),
                DER.extension([0x55, 0x1D, 0x0F], isCritical: true, Data([0x03, 0x02, 0x07, 0x80])),
                DER.extension([0x55, 0x1D, 0x25], DER.sequence(DER.tag(0x06, Data([0x2B, 6, 1, 5, 5, 7, 3, 1])))),
                DER.extension([0x55, 0x1D, 0x23], DER.sequence(DER.tag(0x80, Self.identifier(key.publicKey)))),
                DER.extension([0x55, 0x1D, 0x11], DER.sequence(places)),
            ], name: "Kanonotan"
        )
        let kind = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary
        guard let certificate = SecCertificateCreateWithData(nil, data as CFData), let secret = SecKeyCreateWithData(own.x963Representation as CFData, kind, nil),
              let identity = SecIdentityCreate(nil, certificate, secret) else { throw CocoaError(.coderInvalidValue) }
        return ServerIdentity(value: identity)
    }

    private static func sign(_ subject: P256.Signing.PublicKey, by key: P256.Signing.PrivateKey, from start: Date, days: Double, extensions: [Data], name: String) throws -> Data {
        let algorithm = DER.sequence(DER.tag(0x06, Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 4, 3, 2])))
        var serial = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        // Positive, and of a constant length.
        serial[0] = serial[0] & 0x3F | 0x40
        let body = DER.sequence(
            DER.tag(0xA0, DER.tag(0x02, Data([2]))), DER.tag(0x02, serial), algorithm, Self.name("Kanonotan private authority"),
            DER.sequence(DER.time(start), DER.time(start.addingTimeInterval(days * 86_400))), Self.name(name),
            subject.derRepresentation, DER.tag(0xA3, DER.sequence(extensions))
        )
        let signature = try key.signature(for: body).derRepresentation
        return DER.sequence(body, algorithm, DER.tag(0x03, Data([0]) + signature))
    }

    private static func name(_ text: String) -> Data {
        DER.sequence(DER.tag(0x31, DER.sequence(DER.tag(0x06, Data([0x55, 4, 3])), DER.tag(0x0C, Data(text.utf8)))))
    }

    private static func identifier(_ key: P256.Signing.PublicKey) -> Data { Data(Insecure.SHA1.hash(data: key.x963Representation)) }

    private static func bytes(of address: String) -> Data? {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        return parts.count == 4 ? Data(parts) : nil
    }
}

/// The few forms a certificate is written in.
private enum DER {
    static let `true` = Data([0x01, 0x01, 0xFF])

    static func tag(_ tag: UInt8, _ body: Data) -> Data {
        var size = body.count, length: [UInt8] = []
        if size < 128 { length = [UInt8(size)] } else {
            while size > 0 { length.insert(UInt8(size & 255), at: 0); size >>= 8 }
            length.insert(0x80 | UInt8(length.count), at: 0)
        }
        return Data([tag]) + length + body
    }

    static func sequence(_ parts: [Data]) -> Data { tag(0x30, parts.reduce(Data(), +)) }
    static func sequence(_ parts: Data...) -> Data { sequence(parts) }

    static func `extension`(_ id: [UInt8], isCritical: Bool = false, _ value: Data) -> Data {
        sequence(tag(0x06, Data(id)), isCritical ? `true` : Data(), tag(0x04, value))
    }

    static func time(_ date: Date) -> Data {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let p = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = p.year ?? 0, rest = [p.month, p.day, p.hour, p.minute, p.second].map { String(format: "%02d", $0 ?? 0) }.joined() + "Z"
        // Two digits until 2049, as the standard wants.
        return year < 2050 ? tag(0x17, Data((String(format: "%02d", year % 100) + rest).utf8)) : tag(0x18, Data((String(format: "%04d", year) + rest).utf8))
    }
}
