import Foundation
import Security

protocol ProviderSecretStoring {
    @discardableResult
    func save(
        key: String,
        value: String,
        accessGroup: String?
    ) -> Bool
    func load(key: String, accessGroup: String?) -> String?
    @discardableResult
    func delete(key: String, accessGroup: String?) -> Bool
}

struct KeychainProviderSecretStore: ProviderSecretStoring {
    @discardableResult
    func save(
        key: String,
        value: String,
        accessGroup: String?
    ) -> Bool {
        KeychainHelper.save(
            key: key,
            value: value,
            accessGroup: accessGroup
        )
    }

    func load(key: String, accessGroup: String?) -> String? {
        KeychainHelper.load(key: key, accessGroup: accessGroup)
    }

    @discardableResult
    func delete(key: String, accessGroup: String?) -> Bool {
        KeychainHelper.delete(key: key, accessGroup: accessGroup)
    }
}

public enum KeychainHelper {
    static var service: String {
        CLIPulseRuntimeEnvironment.current.keychainService
    }

    /// The app-group keychain access group shared by the main app, the
    /// LoginItem helper, and the .pkg daemon. Bare group string (no
    /// `$(AppIdentifierPrefix)`) — Apple's keychain APIs auto-prepend the
    /// team prefix at query time. Mirrors `HelperConfig.keychainAccessGroup`
    /// and the `keychain-access-groups` entry in the app/LoginItem/.pkg
    /// entitlements. Items written into this group are readable by every
    /// process that declares the group, with NO per-item consent prompt.
    public static var sharedAccessGroup: String {
        CLIPulseRuntimeEnvironment.current.keychainAccessGroup
    }

    // MARK: - Test seam

    /// In-memory stand-in for the login Keychain, honoured ONLY under XCTest.
    ///
    /// `load` searches the legacy file-based keychain — the query carries no
    /// `kSecUseDataProtectionKeychain` — so a test binary, whose signature does
    /// not match the ACL on items the shipped app wrote, makes macOS raise the
    /// "wants to use information stored by ... in your keychain" dialog this
    /// file already describes above. Headless there is nobody to click it, and
    /// `SecItemCopyMatching` blocks in `mach_msg` indefinitely.
    ///
    /// Not hypothetical. `applyAuthenticatedState` reads `storedToken` to build
    /// its notification userInfo, so every test that signs in inherited that
    /// stall: it wedged the 2200-test suite past a 9-minute timeout, and had
    /// surfaced earlier as one 27s test that a re-run at 0.037s made look like
    /// a one-off blip. CI cannot catch it — a fresh runner keychain answers
    /// `errSecItemNotFound` immediately — so it only ever bites on a developer
    /// machine, where it reads as "the test suite hangs" with no other clue.
    ///
    /// Active for the WHOLE test bundle, not opt-in per class, because the
    /// blocking read is not something a test asks for: `AppState.init` starts a
    /// MainActor task that calls `restoreSession()` (AppState.swift:830), so
    /// merely constructing an `AppState` — which dozens of tests do — arms it.
    /// When it blocks it holds the main actor, and the next test that needs the
    /// main actor deadlocks. That is why `CookieResolverTests` passed alone in
    /// 0.005s and hung in the full run: it was the victim, not the cause. An
    /// opt-in seam would have to be remembered by every future test that ever
    /// touches `AppState`, which is exactly the kind of thing nobody remembers.
    ///
    /// Gated on XCTest actually being loaded, so the shipped app cannot take
    /// this path: in production, auth tokens come from the Keychain, full stop.
    nonisolated(unsafe) public static var inMemoryStoreForTesting: [String: String] = [:]

    private static let isRunningUnderXCTest = NSClassFromString("XCTestCase") != nil

    /// 1.61: the in-memory store behaves as a locked iPhone's Keychain does for
    /// `WhenUnlocked` items: reads find nothing readable, writes and deletes
    /// fail. `lockedKeysForTesting` locks only the keys it names. Honoured only
    /// under XCTest.
    nonisolated(unsafe) public static var lockedForTesting = false
    nonisolated(unsafe) public static var lockedKeysForTesting: Set<String> = []

    private static func isLockedForTesting(_ key: String) -> Bool {
        lockedForTesting || lockedKeysForTesting.contains(key)
    }

    /// 1.61: what a read found. `load` reports all but `.value` as nil.
    public enum Read: Equatable, Sendable {
        case value(String)
        /// `errSecItemNotFound`: there is no such item.
        case absent
        /// `errSecInteractionNotAllowed`: there may be one, but the device (an
        /// iPhone; a Mac whose login keychain is locked) is locked.
        case locked
        /// Any other failure, which up to 1.61 every reader took for "none",
        /// and still does: only a lock is worth waiting for.
        case failed
    }

    /// - Parameter quiet: 1.64 (SEN-1): fail instead of letting macOS show its
    ///   "wants to use information stored in your keychain" dialog
    ///   (`errSecInteractionNotAllowed`, read as `.locked`). See `load`.
    public static func read(key: String, accessGroup: String? = nil, quiet: Bool = false) -> Read {
        if isRunningUnderXCTest {
            if isLockedForTesting(key) { return .locked }
            return inMemoryStoreForTesting[testStoreKey(key, accessGroup)].map(Read.value) ?? .absent
        }
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let group = accessGroup {
            query[kSecAttrAccessGroup as String] = group
        }
        if quiet { addNoDialog(to: &query) }
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        return read(status: status, data: item as? Data)
    }

    /// The outcome of a read, from its status and data. Separate so the
    /// mapping can be tested without a Keychain.
    static func read(status: OSStatus, data: Data?) -> Read {
        switch status {
        case errSecSuccess:
            guard let data, let value = String(data: data, encoding: .utf8) else { return .failed }
            return .value(value)
        case errSecItemNotFound:
            return .absent
        case errSecInteractionNotAllowed:
            return .locked
        default:
            return .failed
        }
    }

    private static func testStoreKey(_ key: String, _ accessGroup: String?) -> String {
        "\(accessGroup ?? "-")|\(key)"
    }

    /// 1.64 (SEN-1): the no-dialog flag `ClaudeCredentials`, `ZedCollector`
    /// and the Chrome importer's no-UI read already set. macOS only: the
    /// legacy keychain's access-list dialog is a Mac thing, and the flag is
    /// deprecated on iOS.
    private static func addNoDialog(to query: inout [String: Any]) {
        #if os(macOS)
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        #endif
    }

    /// One-time migration: re-home a keychain item that was written WITHOUT
    /// an access group (so its ACL trusts only the writing app) into
    /// `sharedAccessGroup`, so the LoginItem helper can read it without the
    /// recurring "wants to use information stored by ... in your keychain"
    /// consent prompt. Safe to call on every launch — idempotent and
    /// prompt-free, because it runs in the MAIN APP reading its OWN item.
    ///
    /// We intentionally do NOT delete the legacy no-group copy afterward: a
    /// `SecItemDelete` that omits `kSecAttrAccessGroup` is not reliably
    /// scoped once the app declares `keychain-access-groups`, so deleting it
    /// could wipe the group value we just wrote. A lingering no-group
    /// duplicate is harmless — every reader now queries the group explicitly.
    public static func migrateToSharedGroup(key: String) {
        // Already present in the shared group (migrated earlier, or written
        // there by a newer build) ⇒ nothing to do. Guard also prevents
        // clobbering a fresher in-group value with a stale legacy copy.
        if load(key: key, accessGroup: sharedAccessGroup) != nil { return }
        // Read the legacy (no access group) item. The main app reading its
        // own item never triggers a consent prompt.
        guard let legacy = load(key: key), !legacy.isEmpty else { return }
        save(key: key, value: legacy, accessGroup: sharedAccessGroup)
    }

    @discardableResult
    public static func save(
        key: String,
        value: String,
        accessGroup: String? = nil
    ) -> Bool {
        guard let data = value.data(using: .utf8) else {
            return false
        }
        if isRunningUnderXCTest {
            if isLockedForTesting(key) { return false }
            inMemoryStoreForTesting[testStoreKey(key, accessGroup)] = value
            return true
        }
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        if let group = accessGroup {
            query[kSecAttrAccessGroup as String] = group
        }
        // Atomic: try update first, fall back to add if item doesn't exist
        // NOTE: kSecAttrAccessible must NOT be in update attrs — Apple rejects it with errSecParam
        let updateAttrs: [String: Any] = [
            kSecValueData as String: data,
        ]
        let status = SecItemUpdate(query as CFDictionary, updateAttrs as CFDictionary)
        if status == errSecSuccess {
            return true
        }
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            // v1.21 D3: WhenUnlockedThisDeviceOnly is tighter than the previous
            // AfterFirstUnlock — token is unreadable while device is locked AND
            // never syncs via iCloud Keychain (which AfterFirstUnlock could,
            // if kSecAttrSynchronizable were ever set). Main-app reads tokens
            // only while user is interacting (= device unlocked), so the
            // tighter access class is compatible. Existing items keep their
            // old accessibility until natural rotation rewrites them — no
            // explicit migration needed (Apple rejects accessibility changes
            // in SecItemUpdate with errSecParam, so the safe path is just
            // new writes = tighter, old items continue to work as-is).
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let addStatus =
                SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus == errSecSuccess {
                return true
            }
            if addStatus == errSecDuplicateItem {
                return SecItemUpdate(
                    query as CFDictionary,
                    updateAttrs as CFDictionary
                ) == errSecSuccess
            }
        }
        return false
    }

    /// - Parameter quiet: 1.64 (SEN-1): fail (nil) instead of letting macOS
    ///   show its dialog. An item written with no access group trusts only the
    ///   process that created it, and the app and the LoginItem helper share
    ///   this service, so each can find the other's item and be asked about
    ///   it, in a refresh nobody started. Claude Code's copy
    ///   (`ClaudeCredentials`) is read this way; every other caller keeps
    ///   today's read.
    public static func load(key: String, accessGroup: String? = nil, quiet: Bool = false) -> String? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let group = accessGroup {
            query[kSecAttrAccessGroup as String] = group
        }
        if quiet { addNoDialog(to: &query) }
        if isRunningUnderXCTest {
            if isLockedForTesting(key) { return nil }
            return inMemoryStoreForTesting[testStoreKey(key, accessGroup)]
        }
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// 1.61 (B1): whether the Keychain says there is no such item, as opposed
    /// to `load` returning nil for any failure (a locked device reads every
    /// `WhenUnlocked` item as missing). True only for `errSecItemNotFound`.
    public static func isAbsent(key: String, accessGroup: String? = nil) -> Bool {
        if isRunningUnderXCTest {
            if isLockedForTesting(key) { return false }
            return inMemoryStoreForTesting[testStoreKey(key, accessGroup)] == nil
        }
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let group = accessGroup {
            query[kSecAttrAccessGroup as String] = group
        }
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecItemNotFound
    }

    @discardableResult
    public static func delete(
        key: String,
        accessGroup: String? = nil
    ) -> Bool {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        if let group = accessGroup {
            query[kSecAttrAccessGroup as String] = group
        }
        if isRunningUnderXCTest {
            if isLockedForTesting(key) { return false }
            inMemoryStoreForTesting[testStoreKey(key, accessGroup)] = nil
            return true
        }
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
