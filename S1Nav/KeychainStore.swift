import Foundation
import Security

/// Penyimpanan auth key lokal di Keychain iPhone.
/// Key tidak pernah dikirim ke mana pun oleh app ini; hanya dipakai
/// (nanti) untuk handshake BLE langsung ke watch.
enum KeychainStore {
    private static let service = "com.fahrez.s1nav"
    private static let account = "xiaomi-auth-key"

    static func saveAuthKey(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    static func loadAuthKey() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func deleteAuthKey() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }

    /// Auth key Xiaomi = 16 byte = 32 karakter hex (boleh diawali 0x).
    static func isValidAuthKeyFormat(_ key: String) -> Bool {
        var k = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if k.hasPrefix("0x") { k.removeFirst(2) }
        guard k.count == 32 else { return false }
        return k.allSatisfy { $0.isHexDigit }
    }
}
