import Foundation
import Security

enum KeychainMCPSecretStore {
    private static let service = "com.iclaw.app.mcp"

    static func save(_ secret: String, reference: String) throws {
        let data = Data(secret.utf8)
        SecItemDelete(query(reference: reference) as CFDictionary)
        var attributes = query(reference: reference)
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw MCPClientError.credentialStoreFailed(status) }
    }

    static func load(reference: String?) throws -> String? {
        guard let reference else { return nil }
        var attributes = query(reference: reference)
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else {
            throw MCPClientError.credentialLoadFailed(status)
        }
        return value
    }

    static func delete(reference: String?) {
        guard let reference else { return }
        SecItemDelete(query(reference: reference) as CFDictionary)
    }

    private static func query(reference: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: reference]
    }
}
