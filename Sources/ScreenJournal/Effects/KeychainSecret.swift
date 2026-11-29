import Foundation
import JournalCore
import Security

/// One secret in the login Keychain. Read once per launch and then kept in memory: a self-signed app is trusted
/// per build, so every read by a new build shows a Keychain prompt until "Always Allow". A refusal is kept too,
/// so it isn't asked again on every use.
final class KeychainSecret: @unchecked Sendable {
    private static let service = "Screen Journal"
    private let account: String
    private let lock = NSLock()
    private var remembered: String??

    init(account: String) {
        self.account = account
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service, kSecAttrAccount as String: account]
    }

    func read() -> String? {
        lock.withLock {
            if let remembered { return remembered }
            let secret = readKeychain()
            remembered = .some(secret)
            return secret
        }
    }

    private func readKeychain() -> String? {
        var result: AnyObject?
        var lookup = query
        lookup[kSecReturnData as String] = true
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        let secret = String(decoding: data, as: UTF8.self)
        return secret.isEmpty ? nil : secret
    }

    var isSaved: Bool { read() != nil }

    func save(_ secret: String) -> Result<Void, LabelError> {
        remove()
        var item = query
        item[kSecValueData as String] = Data(secret.utf8)
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecSuccess { lock.withLock { remembered = .some(secret) } }
        return status == errSecSuccess ? .success(()) : .failure(LabelError(message: "Keychain refused the secret (\(status))."))
    }

    func remove() {
        SecItemDelete(query as CFDictionary)
        lock.withLock { remembered = .some(nil) }
    }
}
