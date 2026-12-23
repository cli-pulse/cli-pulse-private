#if os(macOS)
import Foundation
import Security
import os

/// Bridges Codex's sign-in from the real filesystem to a keychain item that
/// only CLI Pulse's own programs can read, so the sandboxed helper can ask for
/// the limits without direct file access.
///
/// Flow: Main app resolves bookmarks → reads `~/.codex/auth.json` → writes the
/// access token and account ID → Helper reads them (`CodexCollector`).
///
/// 1.67: only what is read. Up to 1.66 the item also held Codex's renewal
/// token and the sign-ins of Claude, Gemini and Kilo, which nothing read.
public enum CredentialBridge {

    private static let logger = Logger(subsystem: "yyh.CLI-Pulse", category: "CredentialBridge")
    private static let suiteName = "group.yyh.CLI-Pulse"
    private static let credentialsKey = "bridged_credentials"
    private static let accessGroup = "group.yyh.CLI-Pulse"

    // MARK: - Sync (called by main app during refresh)

    /// Read Codex's sign-in via its bookmark and keep the copy up to date:
    /// signed out, the copy goes too. Called during each refresh cycle in
    /// DataRefreshManager.
    public static func syncCredentialsToAppGroup() {
        // Write to Keychain (shared via access group) instead of UserDefaults
        if let codex = bridgedCredentials(
            codexAuth: SandboxFileAccess.read(path: expandPath("~/.codex/auth.json"))),
           let jsonData = try? JSONSerialization.data(withJSONObject: [
               "timestamp": sharedISO8601Formatter.string(from: Date()),
               "credentials": ["Codex": codex],
           ]) {
            saveToKeychain(data: jsonData)
        } else {
            clear()
        }
    }

    /// What the helper needs of an `auth.json` to ask for the limits, or nil
    /// without a sign-in. Never the renewal token: only Codex renews its
    /// sign-in.
    static func bridgedCredentials(codexAuth data: Data?) -> [String: String]? {
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = json["tokens"] as? [String: Any],
              let accessToken = tokens["access_token"] as? String, !accessToken.isEmpty
        else { return nil }
        return ["access_token": accessToken, "account_id": tokens["account_id"] as? String ?? ""]
    }

    /// Remove the copy. The app also does this once as it starts, before its
    /// first refresh writes a new one, so that a copy made by 1.66 does not
    /// outlive the update on a Mac where no refresh reads Codex any more.
    public static func clear() {
        let status = SecItemDelete(keychainQuery() as CFDictionary)
        if status != errSecSuccess, status != errSecItemNotFound {
            logger.error("Keychain delete failed: \(status, privacy: .public)")
        }
    }

    // MARK: - Read (called by helper or collectors)

    /// Read bridged credentials for a provider from Keychain.
    /// Returns nil if no credentials available or data is stale (>5 minutes).
    public static func readBridgedCredentials(provider: String) -> [String: Any]? {
        guard let data = loadFromKeychain() else { return nil }
        return decodeBridgedCredentials(data, provider: provider)
    }

    /// Pure decode + freshness gate, split out of `readBridgedCredentials` so the
    /// staleness logic is unit-testable without the Keychain. Returns nil when the
    /// blob is malformed JSON, older than `maxAge` (default 5 min), or has no entry
    /// for `provider`. A blob with no/unparseable `timestamp` is treated as fresh —
    /// this matches the prior behavior exactly. `now`/`maxAge` are injectable for
    /// deterministic tests.
    static func decodeBridgedCredentials(_ data: Data, provider: String,
                                         now: Date = Date(), maxAge: TimeInterval = 300) -> [String: Any]? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        // v1.50: the `if let` chain used to swallow a parse failure — an
        // unparseable timestamp skipped the whole staleness check and the
        // bridged credential was used regardless of age. Tolerant parse, and an
        // age we cannot determine is treated as too old. A stale credential
        // fails a provider call visibly; a silently-accepted one fails in ways
        // the user cannot attribute.
        if let timestampStr = json["timestamp"] as? String {
            guard let timestamp = sharedISO8601Parse(timestampStr),
                  now.timeIntervalSince(timestamp) <= maxAge else {
                return nil
            }
        }
        let allCreds = json["credentials"] as? [String: Any]
        return allCreds?[provider] as? [String: Any]
    }

    // MARK: - Keychain Storage
    //
    // 1.64 (SEN-1): these calls do not go through `KeychainInteraction`.
    // The item is in the data-protection keychain, which has no access lists,
    // so there is no dialog to allow or keep away.

    private static func keychainQuery() -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.clipulse.credential-bridge",
            kSecAttrAccount as String: credentialsKey,
            kSecAttrAccessGroup as String: accessGroup,
        ]
        // Required on macOS for app-group shared Keychain items (data protection keychain)
        if #available(macOS 10.15, *) {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }

    private static func saveToKeychain(data: Data) {
        let query = keychainQuery()
        // Try update first (atomic), fall back to add
        // NOTE: kSecAttrAccessible must NOT be in update attrs — Apple rejects it
        let updateAttrs: [String: Any] = [
            kSecValueData as String: data,
        ]
        let status = SecItemUpdate(query as CFDictionary, updateAttrs as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            // v1.21 D3: tighter than AfterFirstUnlock — see KeychainHelper.swift
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus != errSecSuccess {
                logger.error("Keychain save failed: \(addStatus, privacy: .public)")
            }
        } else if status != errSecSuccess {
            logger.error("Keychain update failed: \(status, privacy: .public)")
        }
    }

    private static func loadFromKeychain() -> Data? {
        var query = keychainQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return data
    }

    // MARK: - Helpers

    private static func expandPath(_ path: String) -> String {
        if path.hasPrefix("~/") {
            return (realUserHome() as NSString).appendingPathComponent(String(path.dropFirst(2)))
        }
        return path
    }
}
#endif
