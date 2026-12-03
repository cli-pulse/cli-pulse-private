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
    /// entitlements.
    ///
    /// 1.64 (SEN-1) correction: this used to say that every process declaring
    /// the group reads its items with no per-item consent prompt. On macOS
    /// Apple documents an access group as applying only to data-protection
    /// keychain items (`kSecUseDataProtectionKeychain`) or synchronizable ones,
    /// and these queries set neither: the items live in the legacy login
    /// keychain, where the access-list dialog can still appear in a process
    /// that did not write them. Reading them quietly needs a "needs approval"
    /// answer their callers do not have yet (follow-up SEN-1b).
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

    /// 1.64 (SEN-1): under XCTest, unless the test put a fake keychain below
    /// `KeychainInteraction`: then these functions run as they ship, on that.
    /// The real keychain is out of reach either way (`KeychainTestBoundary`).
    private static var usesInMemoryStore: Bool {
        KeychainTestBoundary.isRunningUnderXCTest && KeychainInteraction.shared === KeychainInteraction.live
    }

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
        /// iPhone; a Mac whose login keychain is locked) is locked, or (1.64,
        /// SEN-1) the read was quiet and macOS would have had to ask.
        case locked
        /// 1.64 (SEN-1): a quiet read on a Mac that was not made, because a
        /// keychain dialog of this process is up (`KeychainInteraction`). It
        /// says nothing about the item.
        case deferred
        /// Any other failure, which up to 1.61 every reader took for "none",
        /// and still does: only a lock is worth waiting for.
        case failed
    }

    /// - Parameter quiet: 1.64 (SEN-1): fail instead of letting macOS show its
    ///   "wants to use information stored in your keychain" dialog
    ///   (`KeychainInteraction`; `errSecInteractionNotAllowed`, read as
    ///   `.locked`). See `load`.
    public static func read(key: String, accessGroup: String? = nil, quiet: Bool = false) -> Read {
        if usesInMemoryStore {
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
        if quiet { addNoInterface(to: &query) }
        var item: CFTypeRef?
        let status = KeychainInteraction.shared.copyMatching(query as CFDictionary, &item, mode: quiet ? .quiet : .open)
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
        case KeychainInteraction.deferred:
            return .deferred
        default:
            return .failed
        }
    }

    /// 1.64 (SEN-1): what a write came to. `save` reports all but `.saved` as
    /// false.
    enum Write: Equatable, Sendable {
        /// Of a delete (`remove`): the item is gone, or was not there.
        case saved
        /// Quiet, and not made: see `Read.deferred`.
        case deferred
        /// Quiet, and macOS would have had to ask; or the keychain is locked.
        case needsApproval
        case failed

        init(status: OSStatus) {
            switch status {
            case errSecSuccess: self = .saved
            case KeychainInteraction.deferred: self = .deferred
            case errSecInteractionNotAllowed: self = .needsApproval
            default: self = .failed
            }
        }
    }

    /// 1.64 (SEN-1): a read for something that runs on its own and may have to
    /// ask about this very item, but must not wait behind another one's dialog:
    /// quiet first, and open only when the answer is that macOS has to ask.
    /// `.deferred` while a dialog is up.
    static func readNotBehindADialog(key: String) -> Read {
        let quiet = read(key: key, quiet: true)
        #if os(macOS)
        if quiet == .locked { return read(key: key) }
        #endif
        return quiet
    }

    private static func testStoreKey(_ key: String, _ accessGroup: String?) -> String {
        "\(accessGroup ?? "-")|\(key)"
    }

    /// 1.64 (SEN-1): `kSecUseAuthenticationUIFail`, for items that ask for
    /// Touch ID or a passcode. It does not keep the legacy keychain's
    /// access-list dialog away; the quiet mode does (`KeychainInteraction`).
    /// macOS only: the flag is deprecated on iOS.
    private static func addNoInterface(to query: inout [String: Any]) {
        #if os(macOS)
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        #endif
    }

    /// One-time migration: re-home a keychain item that was written WITHOUT
    /// an access group (so its ACL trusts only the writing app) into
    /// `sharedAccessGroup`, meant to let the LoginItem helper read it without
    /// the recurring "wants to use information stored by ... in your keychain"
    /// consent prompt. 1.64 (SEN-1): for the legacy keychain these queries use,
    /// the group alone does not ensure that (`sharedAccessGroup`). Safe to call
    /// on every launch — idempotent and prompt-free, because it runs in the
    /// MAIN APP reading its OWN item.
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

    /// - Parameter quiet: 1.64 (SEN-1): the save fails (false) instead of
    ///   letting macOS ask: about an item this process may not change (see
    ///   `load`), or, for a new one, to unlock the login keychain. Claude
    ///   Code's copy is saved this way; every other caller keeps today's save.
    @discardableResult
    public static func save(
        key: String,
        value: String,
        accessGroup: String? = nil,
        quiet: Bool = false
    ) -> Bool {
        write(key: key, value: value, accessGroup: accessGroup, quiet: quiet) == .saved
    }

    /// `save`, saying what it came to.
    static func write(key: String, value: String, accessGroup: String? = nil, quiet: Bool) -> Write {
        guard let data = value.data(using: .utf8) else {
            return .failed
        }
        if usesInMemoryStore {
            if isLockedForTesting(key) { return .needsApproval }
            inMemoryStoreForTesting[testStoreKey(key, accessGroup)] = value
            return .saved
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
        // 1.64 (SEN-1): the update, the add and the update after a duplicate
        // all run in this mode.
        let mode: KeychainInteraction.Mode = quiet ? .quiet : .open
        let keychain = KeychainInteraction.shared
        var updateQuery = query
        if quiet { addNoInterface(to: &updateQuery) }
        let status = keychain.update(updateQuery as CFDictionary, updateAttrs as CFDictionary, mode: mode)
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
            let addStatus = keychain.add(addQuery as CFDictionary, mode: mode)
            if addStatus == errSecDuplicateItem {
                return Write(status: keychain.update(
                    updateQuery as CFDictionary, updateAttrs as CFDictionary, mode: mode))
            }
            return Write(status: addStatus)
        }
        return Write(status: status)
    }

    /// - Parameter quiet: 1.64 (SEN-1): fail (nil) instead of letting macOS
    ///   show its dialog (`KeychainInteraction`), and while a dialog for any
    ///   item is up. These items are in the legacy login keychain, whose
    ///   access list trusts the process that created an item, and the app and
    ///   the LoginItem helper share this service, so each can find the other's
    ///   item and be asked about it, in a refresh nobody started. Claude Code's
    ///   copy (`ClaudeCredentials`), the helper's secret where the app reads it
    ///   (`HelperConfig.loadIfMatchesQuietly`) and the session of a sign-out
    ///   nobody clicked are read this way; every other caller keeps today's
    ///   read for now (SEN-1b, `sharedAccessGroup`).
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
        if quiet { addNoInterface(to: &query) }
        if usesInMemoryStore {
            if isLockedForTesting(key) { return nil }
            return inMemoryStoreForTesting[testStoreKey(key, accessGroup)]
        }
        var item: CFTypeRef?
        let status = KeychainInteraction.shared.copyMatching(query as CFDictionary, &item, mode: quiet ? .quiet : .open)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// 1.61 (B1): whether the Keychain says there is no such item, as opposed
    /// to `load` returning nil for any failure (a locked device reads every
    /// `WhenUnlocked` item as missing). True only for `errSecItemNotFound`.
    public static func isAbsent(key: String, accessGroup: String? = nil) -> Bool {
        if usesInMemoryStore {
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
        return KeychainInteraction.shared.copyMatching(query as CFDictionary, nil, mode: .open) == errSecItemNotFound
    }

    /// - Parameter quiet: 1.64 (SEN-1): fail instead of letting macOS ask, and
    ///   while a keychain dialog of this process is up. See `load`.
    @discardableResult
    public static func delete(
        key: String,
        accessGroup: String? = nil,
        quiet: Bool = false
    ) -> Bool {
        remove(key: key, accessGroup: accessGroup, quiet: quiet) == .saved
    }

    /// `delete`, saying what it came to: a quiet one that was turned away is
    /// not one macOS would have had to ask about.
    static func remove(key: String, accessGroup: String? = nil, quiet: Bool) -> Write {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        if let group = accessGroup {
            query[kSecAttrAccessGroup as String] = group
        }
        if usesInMemoryStore {
            if isLockedForTesting(key) { return .needsApproval }
            inMemoryStoreForTesting[testStoreKey(key, accessGroup)] = nil
            return .saved
        }
        let status = KeychainInteraction.shared.delete(query as CFDictionary, mode: quiet ? .quiet : .open)
        return status == errSecItemNotFound ? .saved : Write(status: status)
    }
}
