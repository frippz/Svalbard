import Foundation
import Security

/// Holds at most one S3 access key. Every call throws when the store fails;
/// `nil` only ever means that no key is saved.
protocol S3AccessKeyStore: Sendable {
    /// The saved key's ID, without reading its secret.
    func savedID() async throws -> String?
    func load() async throws -> S3AccessKey?
    /// Replaces any saved key.
    func save(_ key: S3AccessKey) async throws
    func remove() async throws
}

struct KeychainError: Error, Equatable {
    var status: OSStatus

    /// The system's text for the status. It is made from the status alone, so
    /// it cannot contain an item's values.
    var reason: String {
        SecCopyErrorMessageString(status, nil) as String? ?? "Keychain error \(status)"
    }
}

/// Stores the key as one generic password: the account is the key's ID and
/// the password its secret. An actor, so Keychain calls, which can wait on a
/// system prompt, never run on the main actor.
///
/// Uses the file-based login keychain, which does not sync through iCloud.
/// The data protection keychain needs an entitlement authorized by a
/// provisioning profile, which ad-hoc signing does not have:
/// https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains
actor KeychainS3AccessKeyStore: S3AccessKeyStore {
    /// The item's name in Keychain Access.
    static let label = "Svalbard S3 access key"

    private let service: String

    init(service: String = "se.frodlund.Svalbard.s3-access-key") {
        self.service = service
    }

    func savedID() throws -> String? {
        // Settings needs no secret, and reading attributes alone brought up
        // no prompt for another build's item on macOS 27.3 (a manual check;
        // unverified as a guarantee).
        try item(returning: kSecReturnAttributes).map(id(of:))
    }

    func load() throws -> S3AccessKey? {
        guard let item = try item(returning: kSecReturnAttributes, kSecReturnData) else { return nil }
        guard let data = item[kSecValueData] as? Data,
              let secret = String(data: data, encoding: .utf8)
        else { throw KeychainError(status: errSecDecode) }
        return S3AccessKey(id: try id(of: item), secret: secret)
    }

    func save(_ key: S3AccessKey) throws {
        let values: [CFString: Any] = [
            kSecAttrAccount: key.id,
            kSecValueData: Data(key.secret.utf8),
        ]
        // Update in place: deleting first would lose the old key whenever the
        // add then failed.
        let updated = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        guard updated == errSecItemNotFound else { return try check(updated) }

        var item = query.merging(values) { $1 }
        item[kSecAttrLabel] = Self.label
        try check(SecItemAdd(item as CFDictionary, nil))
    }

    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service]
    }

    private func item(returning parts: CFString...) throws -> [CFString: Any]? {
        var request = query
        for part in parts { request[part] = true }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let item = result as? [CFString: Any] else { throw KeychainError(status: errSecDecode) }
        return item
    }

    private func id(of item: [CFString: Any]) throws -> String {
        guard let id = item[kSecAttrAccount] as? String else { throw KeychainError(status: errSecDecode) }
        return id
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }
}
