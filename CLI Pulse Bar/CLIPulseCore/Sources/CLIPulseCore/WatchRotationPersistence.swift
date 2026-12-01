import Foundation
import os

private let watchRotationLogger = Logger(subsystem: "com.clipulse", category: "WatchRotation")

/// 1.64 (P2-7): writes each new pair of the Watch's own session (signed in on
/// the Watch with a code) to the Watch's Keychain. `WatchAppState.init` hands
/// `handler` to its API client (`APIClient.setTokenRefreshHandler`) before the
/// launch's restore starts. Up to 1.63 the Watch set no handler: a refresh
/// rotated the refresh token on the server and in the client's memory only,
/// the next launch restored the spent one, and the refusal signed it out.
///
/// `persist` runs under the API client's sign-out fence lock, so it only
/// writes: never the fence API, never the main thread, never a notification.
/// Lock order: the fence's lock → this lock → the Keychain. The main thread
/// takes only this lock (`hasUnsavedRotation`) and lets it go before it awaits
/// the client.
///
/// A write the Keychain refuses (a Watch locked while a refresh was out) is
/// only flagged here. The pair stays in the client, which writes it again
/// under its fence (`retryUnsaved(through:)`). No token is kept here.
public final class WatchRotationPersistence: @unchecked Sendable {
    typealias Save = @Sendable (_ key: String, _ value: String) -> Bool

    private let lock = NSLock()
    private var unsaved = false
    private let save: Save

    public convenience init() { self.init(save: { KeychainHelper.save(key: $0, value: $1) }) }
    init(save: @escaping Save) { self.save = save }

    /// For `APIClient.setTokenRefreshHandler`. Captures this object only,
    /// never the Watch's app state.
    public var handler: @Sendable (String, String) -> Void {
        { [self] access, refresh in self.persist(access: access, refresh: refresh) }
    }

    /// The refresh token first, and the access token only once that is
    /// written. A refused write leaves the older pair whole, or the new
    /// refresh token with the older access token (one more refresh at the
    /// next launch). It never leaves the spent refresh token beside a newer
    /// access token. Only the two token items: the session record is the
    /// sign-in's. A pair without a refresh token is not the Watch's own: the
    /// iPhone's session is renewed through the iPhone and never reaches the
    /// handler (`performRenewal`), so this is a second check.
    func persist(access: String, refresh: String) {
        guard !access.isEmpty, !refresh.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        let wrote = save(WatchSignOut.refreshTokenKey, refresh)
            && save(WatchSignOut.accessTokenKey, access)
        if !wrote { watchRotationLogger.error("rotated pair not written; written again before the next refresh") }
        unsaved = !wrote
    }

    /// Whether the last pair handed over was refused. Only a write that goes
    /// through clears it.
    var hasUnsavedRotation: Bool { lock.lock(); defer { lock.unlock() }; return unsaved }

    /// Called before each data refresh (`WatchAppState.refreshAll`). A refused
    /// pair is written again from the pair the client holds now, which is its
    /// newest, under the client's sign-out fence (`persistHeldPairAgain`).
    /// Nothing is written once a sign-out or a new sign-in has fenced the
    /// session, and nothing for a session the iPhone renews. The flag is not
    /// cleared when the client has nothing to write: clearing it here could
    /// race a newer session's refused write and lose that one.
    public func retryUnsaved(through api: APIClient) async {
        guard hasUnsavedRotation else { return }
        await api.persistHeldPairAgain()
    }
}
