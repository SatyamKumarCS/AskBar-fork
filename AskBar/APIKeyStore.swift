//
//  APIKeyStore.swift
//  AskBar
//
//  API keys belong in the Keychain, not in UserDefaults. The resolver also
//  migrates keys written by older AskBar builds so existing users do not have
//  to re-enter them.
//

import Foundation
import Security

struct KeychainStore {
    let service: String

    func read(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    func write(_ value: String, account: String) -> Bool {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]

        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            status = SecItemAdd(addQuery as CFDictionary, nil)
        }
        return status == errSecSuccess
    }

    @discardableResult
    func delete(account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

struct APIKeyResolver {
    let keychain: KeychainStore
    let defaults: UserDefaults

    func key(for provider: AIProvider) -> String? {
        if let stored = Self.normalized(keychain.read(account: provider.apiKeyDefaultsKey)) {
            return stored
        }

        // One-time migration from the legacy plaintext UserDefaults storage.
        if let legacy = Self.normalized(defaults.string(forKey: provider.apiKeyDefaultsKey)) {
            if keychain.write(legacy, account: provider.apiKeyDefaultsKey) {
                defaults.removeObject(forKey: provider.apiKeyDefaultsKey)
            }
            return legacy
        }
        return nil
    }

    @discardableResult
    func setKey(_ rawKey: String, for provider: AIProvider) -> Bool {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: { $0.isNewline }) else {
            keychain.delete(account: provider.apiKeyDefaultsKey)
            defaults.removeObject(forKey: provider.apiKeyDefaultsKey)
            return false
        }

        defaults.removeObject(forKey: provider.apiKeyDefaultsKey)
        return keychain.write(trimmed, account: provider.apiKeyDefaultsKey)
    }

    private static func normalized(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: { $0.isNewline }) else { return nil }
        return trimmed
    }
}

enum APIKeyStore {
    static let shared = APIKeyResolver(
        keychain: KeychainStore(service: "com.aryankinha.AskBar"),
        defaults: .standard
    )

    static func key(for provider: AIProvider) -> String? {
        shared.key(for: provider)
    }

    @discardableResult
    static func setKey(_ key: String, for provider: AIProvider) -> Bool {
        shared.setKey(key, for: provider)
    }
}
