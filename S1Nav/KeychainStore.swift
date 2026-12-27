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

extension KeychainStore {
    /// Semua kandidat auth key (Mi Fitness bisa menyimpan key binding lama
    /// di samping yang baru). Disimpan koma-terpisah di item yang sama.
    static func loadAuthKeys() -> [String] {
        guard let stored = loadAuthKey() else { return [] }
        return stored.split(separator: ",").map(String.init)
            .filter { isValidAuthKeyFormat($0) }
    }

    static func saveAuthKeys(_ keys: [String]) -> Bool {
        var unique: [String] = []
        for key in keys.map({ $0.lowercased() }) where isValidAuthKeyFormat(key) && !unique.contains(key) {
            unique.append(key)
        }
        guard !unique.isEmpty else { return false }
        return saveAuthKey(unique.joined(separator: ","))
    }

    /// Key yang berhasil auth dipindah ke depan supaya dicoba duluan.
    static func promoteAuthKey(_ key: String) {
        var keys = loadAuthKeys()
        keys.removeAll { $0 == key.lowercased() }
        keys.insert(key.lowercased(), at: 0)
        _ = saveAuthKeys(keys)
    }

    static func hexData(_ hex: String) -> Data? {
        var k = hex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if k.hasPrefix("0x") { k.removeFirst(2) }
        guard k.count == 32, k.allSatisfy(\.isHexDigit) else { return nil }
        var out = Data()
        var index = k.startIndex
        while index < k.endIndex {
            let next = k.index(index, offsetBy: 2)
            guard let byte = UInt8(k[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        return out
    }
}
