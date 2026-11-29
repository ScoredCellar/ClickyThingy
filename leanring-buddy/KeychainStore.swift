//
//  KeychainStore.swift
//  leanring-buddy
//
//  Stores API keys and tokens in the macOS login Keychain instead of
//  UserDefaults, so secrets are encrypted at rest and never land in a
//  plist. Values are cached in memory after the first read so macOS
//  doesn't prompt repeatedly during a session.
//

import Foundation
import Security

enum KeychainStore {
    private static let keychainServiceName = "com.clicky.api-keys"

    /// In-memory cache keyed by account. `.some(nil)` means "we looked and
    /// there is nothing stored", which saves a Keychain round trip.
    private static var cachedValuesByAccount: [String: String?] = [:]

    static func readSecret(forAccount account: String) -> String? {
        if let cachedValue = cachedValuesByAccount[account] {
            return cachedValue
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainServiceName,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var queryResult: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &queryResult)

        guard status == errSecSuccess,
              let secretData = queryResult as? Data,
              let secretString = String(data: secretData, encoding: .utf8) else {
            cachedValuesByAccount[account] = .some(nil)
            return nil
        }

        cachedValuesByAccount[account] = .some(secretString)
        return secretString
    }

    static func hasSecret(forAccount account: String) -> Bool {
        guard let storedSecret = readSecret(forAccount: account) else { return false }
        return !storedSecret.isEmpty
    }

    /// Saves (or replaces) a secret. Passing an empty string deletes it.
    static func saveSecret(_ secret: String, forAccount account: String) {
        let trimmedSecret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSecret.isEmpty else {
            deleteSecret(forAccount: account)
            return
        }

        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainServiceName,
            kSecAttrAccount as String: account
        ]

        let secretData = Data(trimmedSecret.utf8)
        let updateAttributes: [String: Any] = [kSecValueData as String: secretData]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, updateAttributes as CFDictionary)

        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = secretData
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus != errSecSuccess {
                print("⚠️ Keychain: failed to save \(account) (status \(addStatus))")
            }
        } else if updateStatus != errSecSuccess {
            print("⚠️ Keychain: failed to update \(account) (status \(updateStatus))")
        }

        cachedValuesByAccount[account] = .some(trimmedSecret)
        NotificationCenter.default.post(name: .clickySecretsDidChange, object: account)
    }

    static func deleteSecret(forAccount account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainServiceName,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        cachedValuesByAccount[account] = .some(nil)
        NotificationCenter.default.post(name: .clickySecretsDidChange, object: account)
    }
}

extension Notification.Name {
    static let clickySecretsDidChange = Notification.Name("clickySecretsDidChange")
}

/// Well-known Keychain account names for non-AI secrets.
nonisolated enum KeychainAccounts {
    static let clickyWorkerAccessToken = "worker.accessToken"
    static let elevenLabsAPIKey = "tts.elevenlabs"
    static let openAISpeechAPIKey = "tts.openai"
    static let assemblyAIAPIKey = "stt.assemblyai"
    static let openAITranscriptionAPIKey = "stt.openai"
    static let braveSearchAPIKey = "search.brave"

    static func mcpServerSecret(serverIdentifier: String) -> String {
        "mcp.\(serverIdentifier)"
    }
}
