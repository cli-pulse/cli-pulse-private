#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 1.65 (A3): when CLI Pulse asks for a folder (`needsScannerFolderAccess`).
///
/// It asks for access to the home folder, a heavyweight ask, so it has to be
/// right both ways: a false no costs an App Store user all of their data, a
/// false yes tells a direct-download user something untrue about their own
/// Mac. The grants alone decide it: whether the scan was empty no longer
/// matters, so nothing has to run first.
@MainActor
final class ScannerFolderAccessTests: XCTestCase {

    private var suite = ""
    private var defaults: UserDefaults!
    private var savedConsent: [(String, Any?)] = []

    override func setUp() async throws {
        suite = "clipulse.xctest.scanner-folders.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        // `AppState` keeps the answer in the standard defaults.
        savedConsent = [LocalScanConsentStore.key, LocalScanConsentStore.v2Key].map {
            ($0, UserDefaults.standard.object(forKey: $0))
        }
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        for (key, value) in savedConsent {
            if let value { UserDefaults.standard.set(value, forKey: key) } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    // MARK: - The rule

    private func asks(sandboxed: Bool, readable: [String]) -> Bool {
        CostUsageScanner.lacksEveryLogFolder(
            CostUsageScanner.logProvidersWithoutFolderAccess(isSandboxed: sandboxed) { path in
                readable.contains { path.contains($0) }
            })
    }

    /// Bookmarks are an App Sandbox mechanism. The direct download never
    /// stores one and reads the folders itself: an empty scan there means no
    /// usage yet, not blocked access.
    func testTheDirectDownloadIsNeverAsked() {
        XCTAssertFalse(asks(sandboxed: false, readable: []))
    }

    func testTheAppStoreBuildIsAskedWhileNeitherProviderCanBeRead() {
        XCTAssertTrue(asks(sandboxed: true, readable: []))
        // One is enough for a first number, whichever of its folders it is.
        for folder in [".claude/projects", ".config/claude", ".codex/sessions", ".codex/archived_sessions"] {
            XCTAssertFalse(asks(sandboxed: true, readable: [folder]), folder)
        }
        XCTAssertFalse(asks(sandboxed: true, readable: [".claude", ".codex"]))
    }

    /// The rule is about both log providers by name: a third one added to the
    /// scan has to be thought about here.
    func testTheRuleNamesTheTwoLogProviders() {
        XCTAssertTrue(CostUsageScanner.lacksEveryLogFolder(["Claude", "Codex"]))
        XCTAssertFalse(CostUsageScanner.lacksEveryLogFolder(["Claude"]))
        XCTAssertFalse(CostUsageScanner.lacksEveryLogFolder([]))
    }

    // MARK: - A saved grant that does not open

    private func bookmarks(opens: Bool) throws -> BookmarkManager {
        let home = realUserHome()
        defaults.set(
            try JSONSerialization.data(withJSONObject: [home: Data("home".utf8).base64EncodedString()]),
            forKey: BookmarkManager.bookmarksKey)
        var system = BookmarkManager.SystemAccess()
        system.make = { Data($0.path.utf8) }
        system.resolve = { _ in (URL(fileURLWithPath: home), false) }
        system.start = { _ in opens }
        let defaults = self.defaults
        return BookmarkManager(role: .owner, isSandboxed: true, system: system, store: { defaults })
    }

    /// macOS can refuse a grant that is on file, which is kept on purpose. The
    /// scan is then as empty as with none, so the folder is asked for.
    func testAGrantThatMacOSWillNotOpenCountsAsNone() throws {
        let refused = try bookmarks(opens: false)
        let stored = defaults.data(forKey: BookmarkManager.bookmarksKey)
        XCTAssertTrue(refused.hasAccess(to: realUserHome() + "/.claude/projects"), "control: it is on file")
        XCTAssertEqual(
            CostUsageScanner.logProvidersWithoutUsableFolderAccess(isSandboxed: true, bookmarks: refused),
            ["Claude", "Codex"])
        XCTAssertEqual(defaults.data(forKey: BookmarkManager.bookmarksKey), stored, "the grant was changed")

        let open = try bookmarks(opens: true)
        XCTAssertEqual(CostUsageScanner.logProvidersWithoutUsableFolderAccess(isSandboxed: true, bookmarks: open), [])
    }

    /// A refresh decides by that, not by what is on file.
    func testTheLiveRefreshAsksWhetherTheGrantsOpen() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/CLIPulseCore/DataRefreshManager.swift"),
            encoding: .utf8)
        let live = try XCTUnwrap(source.range(of: "logProvidersWithoutAccess: {"))
        XCTAssertTrue(source[live.upperBound...].prefix(120).contains("logProvidersWithoutUsableFolderAccess()"))
        XCTAssertFalse(source.contains("logProvidersWithoutFolderAccess("),
                       "a refresh reads the saved grants without opening them")
    }

    // MARK: - The flag

    private func state(
        consent: LocalScanConsent, signedIn: Bool = false, demo: Bool = false, live: Bool = true
    ) -> AppState {
        LocalScanConsentStore.save(consent)
        let state = AppState(
            runtimeEnvironment: live
                ? RefreshAfterSessionRestoreTests.refreshOnlyRuntime
                : .resolveForTesting(infoDictionary: [:], environment: [:]),
            defaults: UploadOutcomeTests.freshDefaults(), performLaunchSetup: false)
        state.isAuthenticated = signedIn
        state.isDemoMode = demo
        state.isLocalMode = !signedIn
        return state
    }

    func testTheFlagFollowsTheGrantsWhileThisMacMayBeRead() {
        let state = self.state(consent: .granted)
        state.updateScannerFolderAccess(unreadable: { ["Claude", "Codex"] })
        XCTAssertTrue(state.needsScannerFolderAccess)
        state.updateScannerFolderAccess(unreadable: { ["Codex"] })
        XCTAssertFalse(state.needsScannerFolderAccess)

        // Signing in lets the scan run with nothing on file.
        let signedIn = self.state(consent: .undecided, signedIn: true)
        signedIn.updateScannerFolderAccess(unreadable: { ["Claude", "Codex"] })
        XCTAssertTrue(signedIn.needsScannerFolderAccess)
    }

    /// Asking for access to logs the user said not to read is the nag that
    /// answer rules out; before the answer, and in Demo, nothing is read.
    func testTheFolderIsNotAskedForWhenNothingMayBeRead() {
        for state in [
            self.state(consent: .declined), self.state(consent: .declined, signedIn: true),
            self.state(consent: .undecided), self.state(consent: .granted, demo: true),
        ] {
            state.updateScannerFolderAccess(unreadable: { XCTFail("the grants were read"); return ["Claude", "Codex"] })
            XCTAssertFalse(state.needsScannerFolderAccess)
            // Nor by a refresh that began before the answer.
            state.setScannerFolderAccessNeeded(true)
            XCTAssertFalse(state.needsScannerFolderAccess)
        }
        // QA and quarantined runtimes never reach the app group.
        let quiet = self.state(consent: .granted, live: false)
        quiet.updateScannerFolderAccess(unreadable: { XCTFail("the grants were read"); return ["Claude", "Codex"] })
        XCTAssertFalse(quiet.needsScannerFolderAccess)
    }

    /// The moments before a refresh runs. This test's process is not
    /// sandboxed, so each of them works out "no" and takes a stale yes away.
    func testAnAnswerAndASignInWorkItOutAtOnce() {
        let answering = self.state(consent: .undecided)
        answering.needsScannerFolderAccess = true
        answering.localScanConsent = .granted
        XCTAssertFalse(answering.needsScannerFolderAccess, "a yes to the scan did not work it out")

        let refusing = self.state(consent: .granted, live: false)
        refusing.needsScannerFolderAccess = true
        refusing.localScanConsent = .declined
        XCTAssertFalse(refusing.needsScannerFolderAccess, "\"Not now\" left the folder banner up")
    }

    func testTheAppAsksAgainAfterTheLaunchTimeRestoreAndTheSignIn() throws {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let app = try String(
            contentsOf: package.deletingLastPathComponent().appendingPathComponent("CLI Pulse Bar/CLIPulseBarApp.swift"),
            encoding: .utf8)
        let restored = try XCTUnwrap(app.range(of: "await BookmarkManager.shared.resolveAllBookmarks()"))
        XCTAssertTrue(app[restored.upperBound...].prefix(200).contains("updateScannerFolderAccess()"))

        let auth = try String(
            contentsOf: package.appendingPathComponent("Sources/CLIPulseCore/AuthManager.swift"), encoding: .utf8)
        let signedIn = try XCTUnwrap(auth.range(of: "func applyAuthenticatedState(_ session: AuthSessionState)"))
        let next = try XCTUnwrap(auth.range(of: "func applySignedOutState()", range: signedIn.upperBound..<auth.endIndex))
        XCTAssertTrue(auth[signedIn.upperBound..<next.lowerBound].contains("updateScannerFolderAccess()"))
    }
}
#endif
