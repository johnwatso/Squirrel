import Foundation
import Security

protocol CredentialStoring: Sendable {
    func password(forAccount account: String) throws -> String?
    func setPassword(_ password: String?, forAccount account: String) throws
}

struct CredentialError: LocalizedError {
    let status: OSStatus

    var errorDescription: String? {
        let reason = SecCopyErrorMessageString(status, nil) as String? ?? "Error \(status)"
        return "Squirrel couldn’t access the UPS password in Keychain. \(reason)"
    }
}

/// NUT passwords live in the login Keychain, never in preferences.
struct KeychainCredentialStore: CredentialStoring {
    private let service = "io.github.johnwatso.Squirrel"

    private func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    func password(forAccount account: String) throws -> String? {
        var lookup = query(account)
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw CredentialError(status: status) }
        guard let data = item as? Data, let password = String(data: data, encoding: .utf8) else {
            throw CredentialError(status: errSecDecode)
        }
        return password
    }

    func setPassword(_ password: String?, forAccount account: String) throws {
        let lookup = query(account)
        guard let password, !password.isEmpty else {
            let status = SecItemDelete(lookup as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw CredentialError(status: status)
            }
            return
        }
        let data = Data(password.utf8)
        let changes = [kSecValueData as String: data]
        var status = SecItemUpdate(lookup as CFDictionary, changes as CFDictionary)
        if status == errSecItemNotFound {
            var item = lookup
            item[kSecValueData as String] = data
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw CredentialError(status: status) }
    }
}
