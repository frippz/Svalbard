import Foundation
import Security

struct KeychainError: Error, Equatable {
    var status: OSStatus

    /// The system's text for the status. It is made from the status alone, so
    /// it cannot contain an item's values.
    var reason: String {
        SecCopyErrorMessageString(status, nil) as String? ?? "Keychain error \(status)"
    }
}

/// One generic password, found by its service name. Every call throws when
/// the Keychain fails; `nil` only ever means that there is no item.
///
/// Uses the file-based login keychain, which does not sync through iCloud.
/// The data protection keychain needs an entitlement authorized by a
/// provisioning profile, which ad-hoc signing does not have:
/// https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains
struct KeychainItem: Sendable {
    let service: String

    /// The item's account, and its password when `withPassword` is set.
    func read(withPassword: Bool) throws -> (account: String, password: Data?)? {
        var request = query
        request[kSecReturnAttributes] = true
        if withPassword { request[kSecReturnData] = true }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let item = result as? [CFString: Any],
              let account = item[kSecAttrAccount] as? String
        else { throw KeychainError(status: errSecDecode) }
        guard withPassword else { return (account, nil) }
        guard let password = item[kSecValueData] as? Data else { throw KeychainError(status: errSecDecode) }
        return (account, password)
    }

    /// Fails with `errSecDuplicateItem` when the item exists:
    /// https://developer.apple.com/documentation/security/secitemadd(_:_:)
    func add(account: String, password: Data, label: String) throws {
        try check(SecItemAdd(query.merging([
            kSecAttrAccount: account,
            kSecValueData: password,
            kSecAttrLabel: label,
        ]) { $1 } as CFDictionary, nil))
    }

    /// Changes the item in place, or adds it when there is none: deleting
    /// first would lose the old one whenever the add then failed.
    func replace(account: String, password: Data, label: String) throws {
        let values: [CFString: Any] = [kSecAttrAccount: account, kSecValueData: password]
        let updated = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        guard updated == errSecItemNotFound else { return try check(updated) }
        try add(account: account, password: password, label: label)
    }

    /// The password as text.
    func readText() throws -> (account: String, text: String)? {
        guard let (account, data) = try read(withPassword: true) else { return nil }
        guard let data, let text = String(data: data, encoding: .utf8) else { throw KeychainError(status: errSecDecode) }
        return (account, text)
    }

    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service]
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }
}
