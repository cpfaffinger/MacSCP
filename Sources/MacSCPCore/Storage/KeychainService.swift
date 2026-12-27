import Foundation
import Security

public enum KeychainCredentialKind: String, Sendable {
    case password
    case keyPassphrase
}

/// Secure macOS Keychain storage for SSH passwords and private key passphrases.
public final class KeychainService: @unchecked Sendable {
    public static let shared = KeychainService()
    private let serviceName: String

    public init(serviceName: String = "com.macscp.credentials") {
        self.serviceName = serviceName
    }

    private func accountKey(sessionID: UUID, kind: KeychainCredentialKind) -> String {
        "\(sessionID.uuidString):\(kind.rawValue)"
    }

    @discardableResult
    public func saveSecret(_ secret: String, for sessionID: UUID, kind: KeychainCredentialKind) -> Bool {
        guard let data = secret.data(using: .utf8) else { return false }
        let account = accountKey(sessionID: sessionID, kind: kind)

        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(deleteQuery as CFDictionary)

        if secret.isEmpty {
            return true
        }

        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked
        ]
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    public func readSecret(for sessionID: UUID, kind: KeychainCredentialKind) -> String? {
        let account = accountKey(sessionID: sessionID, kind: kind)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    public func deleteSecrets(for sessionID: UUID) {
        for kind in [KeychainCredentialKind.password, .keyPassphrase] {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: serviceName,
                kSecAttrAccount as String: accountKey(sessionID: sessionID, kind: kind)
            ]
            SecItemDelete(query as CFDictionary)
        }
    }
}
