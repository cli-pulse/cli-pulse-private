import Foundation
import Combine

/// v1.10 P2-3 slice 3: extracted from `AppState` as part of the god-class
/// decomposition plan. Auth-related observable state lives here so views
/// that only need login/profile/pairing status can observe `AuthState`
/// directly instead of going through the monolithic `AppState`.
///
/// `AppState` still owns the canonical instance (`public let authState`)
/// and exposes the 4 fields as computed forwarders for backward
/// compatibility with internal callers (`AuthManager.applyAuthenticatedState`,
/// `DemoDataProvider`, `DataRefreshManager` contexts) that already mutate
/// `self.isAuthenticated = …` etc. through AppState's implicit `self`.
///
/// Views that previously read `state.isAuthenticated` / `state.userName`
/// now declare `@EnvironmentObject var authState: AuthState` and read
/// `authState.isAuthenticated` / `authState.userName` — so a successful
/// login or pairing update no longer invalidates every AppState-observing
/// view in the tree.
@MainActor
public final class AuthState: ObservableObject {
    @Published public var isAuthenticated = false
    @Published public var isPaired = false
    @Published public var userId: String = ""
    @Published public var userName: String = ""
    @Published public var userEmail: String = ""
    /// Whether THIS Mac still has to be paired although `isPaired` (the
    /// account's flag) is true. Kept current by `AppState.refreshThisMacPairing()`;
    /// always `.notNeeded` off macOS.
    @Published public var thisMacPairing: ThisMacPairing.State = .notNeeded

    /// Settings shows the Set Up Cloud Sync flow: for an account that is not
    /// paired, and for a paired account whose pairing does not include this Mac.
    /// Both run the same flow; `register_helper` adds a device either way.
    public var showsPairingFlow: Bool {
        !isPaired || thisMacPairing != .notNeeded
    }

    /// This Mac is paired to the account. The account card says "Connected" for
    /// it until something has arrived (`AccountSyncBadge`, 1.65; up to 1.64 it
    /// said "Synced" for this alone). `isPaired` alone is the account's
    /// flag, true while any of its devices is paired, so on a Mac that is not
    /// itself paired green would be false.
    public var isThisMacSyncing: Bool {
        isPaired && thisMacPairing == .notNeeded
    }

    public init() {}
}
