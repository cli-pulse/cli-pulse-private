import Foundation

/// Assigns each provider-global compatibility source (CLI files, helper
/// snapshots, environment variables) to exactly one local account.
///
/// Explicit credentials remain account-scoped in `ProviderConfig`/Keychain.
/// This store exists only for legacy sources that cannot identify more than
/// one account. Without an owner, running two configs for the same provider
/// would report the same external account twice.
enum ProviderSharedCredentialOwner {
    enum Lookup: Equatable {
        case unavailable
        case unowned
        case owned(UUID)
        case corrupt
    }

    private static let supportedKinds: Set<ProviderKind> = [
        .claude,
        .codex,
        .gemini,
    ]
    private static let lock = NSLock()

    /// Injectable for focused tests. The production value is shared with the
    /// helper so both processes make the same legacy-account assignment.
    static var defaults: UserDefaults? =
        UserDefaults(suiteName: HelperIPC.suiteName)
    static var synchronizeDefaults:
        (UserDefaults) -> Bool = {
            $0.synchronize()
        }

    #if os(macOS)
    /// Every App/Helper owner mutation uses the same advisory lock as Gemini
    /// credential mutation. Focused tests inject an equivalent lock whose path
    /// is isolated from production state.
    static var mutationLock:
        GeminiCredentialMutationLock = .shared
    #endif

    @discardableResult
    static func reconcile(
        configs: [ProviderConfig]
    ) -> Bool {
        withMutationLock(or: false) {
            lock.withLock {
                guard let defaults else {
                    return false
                }
                _ = synchronizeDefaults(defaults)
                let kinds = supportedKinds.sorted {
                    $0.rawValue < $1.rawValue
                }
                let currentByKind =
                    Dictionary(
                        uniqueKeysWithValues:
                            kinds.map {
                                (
                                    $0,
                                    ownerLookup(
                                        defaults: defaults,
                                        forKey:
                                            ownerKey(
                                                for: $0
                                            )
                                    )
                                )
                            }
                    )
                guard
                    !currentByKind.values.contains(
                        .corrupt
                    )
                else {
                    return false
                }
                for kind in kinds {
                let eligible = configs
                    .filter {
                        $0.kind == kind
                            && $0.isEnabled
                            && $0.sharedCredentialFallbackDisabled != true
                    }
                    .sorted {
                        if $0.sortOrder != $1.sortOrder {
                            return $0.sortOrder < $1.sortOrder
                        }
                        return $0.accountID.uuidString
                            < $1.accountID.uuidString
                    }
                let eligibleIDs = Set(eligible.map(\.accountID))
                let key = ownerKey(for: kind)

                    if
                        case let .owned(current) =
                            currentByKind[kind],
                        eligibleIDs.contains(current)
                    {
                    continue
                }

                if let replacement = eligible.first?.accountID {
                    guard
                        persistOwner(
                            replacement,
                            defaults: defaults,
                            forKey: key
                        )
                    else {
                        return false
                    }
                } else {
                    guard
                        persistOwner(
                            nil,
                            defaults: defaults,
                            forKey: key
                        )
                    else {
                        return false
                    }
                    }
                }
                return true
            }
        }
    }

    /// Returns true for the existing owner, or atomically claims an unowned
    /// global source. Production refreshes call `reconcile` before fan-out,
    /// while this fallback keeps direct strategy calls deterministic.
    static func claim(
        kind: ProviderKind,
        accountID: UUID
    ) -> Bool {
        guard supportedKinds.contains(kind) else { return false }
        return withMutationLock(or: false) {
            lock.withLock {
                guard let defaults else {
                    return false
                }
                _ = synchronizeDefaults(defaults)
                let key = ownerKey(for: kind)
                switch ownerLookup(
                    defaults: defaults,
                    forKey: key
                ) {
                case .owned(let current):
                    return current == accountID
                case .corrupt, .unavailable:
                    return false
                case .unowned:
                    return persistOwner(
                        accountID,
                        defaults: defaults,
                        forKey: key
                    )
                }
            }
        }
    }

    static func isOwner(
        kind: ProviderKind,
        accountID: UUID
    ) -> Bool {
        guard supportedKinds.contains(kind) else { return false }
        return withMutationLock(or: false) {
            lock.withLock {
                guard let defaults else {
                    return false
                }
                _ = synchronizeDefaults(defaults)
                return ownerLookup(
                    defaults: defaults,
                    forKey: ownerKey(for: kind)
                ) == .owned(accountID)
            }
        }
    }

    static func owner(
        kind: ProviderKind
    ) -> UUID? {
        guard supportedKinds.contains(kind) else {
            return nil
        }
        return withMutationLock(
            or: Optional<UUID>.none
        ) {
            lock.withLock {
                guard let defaults else {
                    return nil
                }
                _ = synchronizeDefaults(defaults)
                guard
                    case let .owned(owner) =
                        ownerLookup(
                            defaults: defaults,
                            forKey: ownerKey(
                                for: kind
                            )
                        )
                else {
                    return nil
                }
                return owner
            }
        }
    }

    static func lookup(
        kind: ProviderKind
    ) -> Lookup {
        guard supportedKinds.contains(kind) else {
            return .unavailable
        }
        return withMutationLock(or: .unavailable) {
            lock.withLock {
                guard let defaults else {
                    return .unavailable
                }
                _ = synchronizeDefaults(defaults)
                return ownerLookup(
                    defaults: defaults,
                    forKey: ownerKey(for: kind)
                )
            }
        }
    }

    /// Read-only eligibility check for UI previews. It deliberately does not
    /// claim an unowned shared source; opening and cancelling an editor must
    /// not change credential ownership.
    static func canUse(
        kind: ProviderKind,
        accountID: UUID
    ) -> Bool {
        guard supportedKinds.contains(kind) else { return false }
        return withMutationLock(or: false) {
            lock.withLock {
                guard let defaults else {
                    return false
                }
                _ = synchronizeDefaults(defaults)
                switch ownerLookup(
                    defaults: defaults,
                    forKey: ownerKey(for: kind)
                ) {
                case .unowned:
                    return true
                case .owned(let owner):
                    return owner == accountID
                case .corrupt, .unavailable:
                    return false
                }
            }
        }
    }

    @discardableResult
    static func release(
        kind: ProviderKind,
        accountID: UUID
    ) -> Bool {
        guard supportedKinds.contains(kind) else {
            return false
        }
        return withMutationLock(or: false) {
            lock.withLock {
                guard let defaults else {
                    return false
                }
                _ = synchronizeDefaults(defaults)
                let key = ownerKey(for: kind)
                switch ownerLookup(
                    defaults: defaults,
                    forKey: key
                ) {
                case .unowned:
                    return true
                case .owned(let owner)
                    where owner != accountID:
                    return true
                case .owned:
                    return persistOwner(
                        nil,
                        defaults: defaults,
                        forKey: key
                    )
                case .corrupt, .unavailable:
                    return false
                }
            }
        }
    }

    private static func persistOwner(
        _ owner: UUID?,
        defaults: UserDefaults,
        forKey key: String
    ) -> Bool {
        let previous = defaults.object(
            forKey: key
        )
        if let owner {
            defaults.set(
                owner.uuidString,
                forKey: key
            )
        } else {
            defaults.removeObject(forKey: key)
        }
        let expected: Lookup =
            owner.map(Lookup.owned)
                ?? .unowned
        // The read-back is the check, not `synchronize()`. On macOS 27 that
        // returns false for the app-group suite although the value is stored
        // and reads back in this process and the helper (owner's Mac,
        // 2026-11-22). Requiring true rolled every claim back, so Claude and
        // Gemini never had a token: their collectors were never ready, and
        // their cards showed whatever another device had uploaded. Apple
        // documents `synchronize()` as unnecessary; it is still called so a
        // system where it does flush keeps doing so.
        _ = synchronizeDefaults(defaults)
        guard
            ownerLookup(
                defaults: defaults,
                forKey: key
            ) == expected
        else {
            if let previous {
                defaults.set(
                    previous,
                    forKey: key
                )
            } else {
                defaults.removeObject(
                    forKey: key
                )
            }
            _ = synchronizeDefaults(defaults)
            return false
        }
        return true
    }

    private static func ownerKey(for kind: ProviderKind) -> String {
        "cli_pulse_provider_shared_credential_owner_\(kind.rawValue)"
    }

    private static func ownerLookup(
        defaults: UserDefaults,
        forKey key: String
    ) -> Lookup {
        guard let raw = defaults.object(forKey: key) else {
            return .unowned
        }
        guard
            let value = raw as? String,
            let owner = UUID(uuidString: value)
        else {
            return .corrupt
        }
        return .owned(owner)
    }

    private static func withMutationLock<T>(
        or failure: T,
        _ body: () -> T
    ) -> T {
        #if os(macOS)
        return mutationLock.withLock(
            or: failure,
            body
        )
        #else
        return body()
        #endif
    }
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
