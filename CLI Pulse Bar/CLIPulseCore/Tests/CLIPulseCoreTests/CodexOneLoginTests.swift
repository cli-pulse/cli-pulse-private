#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 1.67: Codex keeps one login at a time, so one account entry reads it. Up to
/// 1.66 every entry did, and two showed the same limits as if they were two
/// accounts'.
final class CodexOneLoginTests: XCTestCase {
    private let first = ProviderConfig(kind: .codex, accountID: UUID(), sortOrder: 0)
    private let second = ProviderConfig(kind: .codex, accountID: UUID(), sortOrder: 1)

    /// Counts the usage requests.
    private final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = 0
        var count: Int { lock.withLock { stored } }
        func note() { lock.withLock { stored += 1 } }
    }

    override func setUpWithError() throws {
        try isolateSharedCredentialOwner()
        // An invented sign-in in a folder of its own. An opaque token has no
        // expiry to read.
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipulse-codex-one-login-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try JSONSerialization
            .data(withJSONObject: ["tokens": ["access_token": "at-invented", "account_id": "account-invented"]])
            .write(to: home.appendingPathComponent("auth.json"))
        setenv("CODEX_HOME", home.path, 1)
        addTeardownBlock {
            unsetenv("CODEX_HOME")
            try? FileManager.default.removeItem(at: home)
        }
    }

    private func collector(_ reads: Reads) -> CodexCollector {
        CodexCollector(resetCredits: nil, usageFetch: { _, _ in
            reads.note()
            return try CodexCollector.parseUsage(Data("""
            {"plan_type":"plus","rate_limit":{
              "primary_window":{"used_percent":12,"limit_window_seconds":18000,"reset_at":1800003600}}}
            """.utf8))
        })
    }

    func testTheSecondCodexEntryDoesNotReadTheLogin() async throws {
        XCTAssertTrue(ProviderSharedCredentialOwner.reconcile(configs: [second, first]))
        let reads = Reads()
        let codex = collector(reads)

        XCTAssertFalse(codex.isAvailable(config: second))
        XCTAssertEqual(codex.readiness(config: second), .notReady(.sharedCredentialTaken))
        do {
            _ = try await codex.collect(config: second)
            XCTFail("the second entry read the first one's login")
        } catch {
            XCTAssertEqual(CollectorRunner.failureOutcome(error, strictPrivacySkips: []),
                           .notReady(.sharedCredentialTaken))
        }
        XCTAssertEqual(reads.count, 0)

        XCTAssertEqual(codex.readiness(config: first), .ready)
        _ = try await codex.collect(config: first)
        XCTAssertEqual(reads.count, 1)

        // The first one gone, or switched off: the login is the second one's.
        XCTAssertTrue(ProviderSharedCredentialOwner.reconcile(configs: [second]))
        XCTAssertEqual(codex.readiness(config: second), .ready)
    }

    /// A whole pass: one account's figures, and the provider reads well.
    func testAPassReadsTheLoginOnce() async throws {
        let reads = Reads()
        let codex = collector(reads)
        let pass = await DataRefreshManager.runCollectorPass(
            providerConfigs: [first, second], collectorResolver: { _ in codex })
        XCTAssertEqual(reads.count, 1, "the same login was read for two accounts")
        XCTAssertEqual(pass.accountResults.map(\.accountID), [first.accountID])
        XCTAssertEqual(pass.providerOutcomes[.codex], .producedData)
    }

    /// When nobody is known to have the login, or that cannot be read (no app
    /// group, no lock file), Codex is not taken away from anybody; and asking
    /// gives it to nobody.
    func testWithoutAKnownOwnerCodexIsReadAsBefore() async throws {
        let reads = Reads()
        let codex = collector(reads)
        XCTAssertEqual(codex.readiness(config: second), .ready)
        _ = try await codex.collect(config: second)
        XCTAssertNil(ProviderSharedCredentialOwner.owner(kind: .codex), "asking claimed the login")

        ProviderSharedCredentialOwner.defaults = nil
        XCTAssertEqual(codex.readiness(config: second), .ready)
        _ = try await codex.collect(config: second)
        XCTAssertEqual(reads.count, 2)
    }

    /// The account rows' "Shared login in use" goes with the login at once: no
    /// refresh follows a change of the accounts.
    @MainActor
    func testTheRowsFollowTheLogin() {
        let state = AppState(
            runtimeEnvironment: HelperRegisteringTestRuntime.runtime,
            defaults: UploadOutcomeTests.freshDefaults(), performLaunchSetup: false)
        state.providerConfigs = [first, second]
        state.saveProviderConfigMetadata()
        XCTAssertEqual(state.providerState.codexAccountsWithoutTheLogin, [second.accountID])

        state.setProviderAccountEnabled(first.accountID, isEnabled: false)
        XCTAssertEqual(state.providerState.codexAccountsWithoutTheLogin, [first.accountID])

        // After a pass too: it settles who has the login itself.
        let refreshed = AppState(
            runtimeEnvironment: RefreshAfterSessionRestoreTests.refreshOnlyRuntime,
            defaults: UploadOutcomeTests.freshDefaults(), performLaunchSetup: false)
        refreshed.providerConfigs = [first, second]
        XCTAssertEqual(refreshed.providerState.codexAccountsWithoutTheLogin, [], "control")
        refreshed.refreshCallbacks().setCollectorOutcomes([.codex: .notReady(.loginExpired)])
        XCTAssertEqual(refreshed.providerState.codexAccountsWithoutTheLogin, [first.accountID])
    }
}

extension XCTestCase {
    /// Gives `ProviderSharedCredentialOwner` a store and a lock of this test's
    /// own until the test ends. The real ones are the installed app's, and a
    /// collector asks them who has this Mac's login.
    func isolateSharedCredentialOwner() throws {
        let suite = "SharedCredentialOwner-\(UUID().uuidString)"
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let lockPath = FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).lock").path
        let defaults = ProviderSharedCredentialOwner.defaults
        let synchronize = ProviderSharedCredentialOwner.synchronizeDefaults
        let lock = ProviderSharedCredentialOwner.mutationLock
        ProviderSharedCredentialOwner.defaults = store
        ProviderSharedCredentialOwner.synchronizeDefaults = { _ in true }
        ProviderSharedCredentialOwner.mutationLock = GeminiCredentialMutationLock(lockFilePath: lockPath)
        addTeardownBlock {
            ProviderSharedCredentialOwner.defaults = defaults
            ProviderSharedCredentialOwner.synchronizeDefaults = synchronize
            ProviderSharedCredentialOwner.mutationLock = lock
            store.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(atPath: lockPath)
        }
    }
}
#endif
