import Foundation
import Security

/// A secret, in the login keychain and nowhere else: the Hugging Face token, unless `account` tells another.
public struct TokenStore: Sendable {
    public struct Failure: Error, Hashable {
        public let status: OSStatus

        public init(status: OSStatus) { self.status = status }
    }

    private let service: String
    private let account: String

    public init(service: String, account: String = "huggingface.co") { (self.service, self.account) = (service, account) }

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }

    public func token() throws -> String? {
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query.merging([kSecReturnData: true]) { $1 } as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw Failure(status: status) }
        return String(data: data, encoding: .utf8)
    }

    /// Nil or blank removes the token.
    public func save(_ token: String?) throws {
        let token = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !token.isEmpty else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
            return
        }
        let value = [kSecValueData: Data(token.utf8)] as [CFString: Any]
        var status = SecItemUpdate(query as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(query.merging(value) { $1 } as CFDictionary, nil) }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }
}
