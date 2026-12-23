import Foundation
import Security
import MiOSFlasherCore

/// Keychain-backed store for the per-vehicle 16-byte Encryption2 pairing key.
/// Mirrors the Android `PairingKeyStore` (SharedPreferences) but keeps the
/// secret out of plain-text app storage.
final class PairingKeyStore {
    private let service = "com.mios.flasher.pairing"
    private let account = "saved-keys"

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    private func loadAll() -> [String: String] {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let dictionary = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return dictionary
    }

    private func saveAll(_ dictionary: [String: String]) {
        guard let data = try? JSONEncoder().encode(dictionary) else { return }
        let query = baseQuery()
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var insert = query
            insert[kSecValueData as String] = data
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(insert as CFDictionary, nil)
        }
    }

    func load(identifier: String) -> [UInt8]? {
        guard let hex = loadAll()[identifier] else { return nil }
        let bytes = Hex.decode(hex)
        return bytes.count == 16 ? bytes : nil
    }

    func save(identifier: String, key: [UInt8]) {
        guard key.count == 16 else { return }
        var all = loadAll()
        all[identifier] = Hex.encode(key).lowercased()
        saveAll(all)
    }

    func remove(identifier: String) {
        var all = loadAll()
        all.removeValue(forKey: identifier)
        saveAll(all)
    }

    func clearAll() {
        SecItemDelete(baseQuery() as CFDictionary)
    }

    func count() -> Int {
        loadAll().count
    }
}
