#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 1.68: what the App Store build was granted of `~/.claude`, and what it does
/// not say while it cannot read the settings there.
///
/// A throwaway suite stands in for the app group; no bookmark is made or
/// opened, and nothing in the home folder is read.
final class ClaudeFolderTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        suite = "clipulse.xctest.claude-folder.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func grants(_ folders: [String]) throws -> (String) -> Bool {
        let stored = Dictionary(uniqueKeysWithValues: folders.map { ($0, Data($0.utf8).base64EncodedString()) })
        defaults.set(try JSONSerialization.data(withJSONObject: stored), forKey: BookmarkManager.bookmarksKey)
        return { [defaults] in BookmarkManager.hasGrant(covering: $0, in: defaults) }
    }

    func testWhatWasGrantedOfTheFolder() throws {
        let home = realUserHome()
        let cases: [(name: String, sandboxed: Bool, granted: [String], missing: Bool, onlyLogs: Bool)] = [
            ("direct download", false, [], false, false),
            ("nothing", true, [], true, false),
            ("the logs", true, [home + "/.claude/projects"], true, true),
            ("the folder", true, [home + "/.claude"], false, false),
            ("the folder and the logs", true, [home + "/.claude", home + "/.claude/projects"], false, false),
            ("the home folder", true, [home], false, false),
            ("Codex only", true, [home + "/.codex"], true, false),
        ]
        for (name, sandboxed, granted, missing, onlyLogs) in cases {
            let hasGrant = try grants(granted)
            XCTAssertEqual(ClaudeFolder.isMissing(isSandboxed: sandboxed, hasGrant: hasGrant), missing, name)
            XCTAssertEqual(ClaudeFolder.onlyLogsGranted(isSandboxed: sandboxed, hasGrant: hasGrant), onlyLogs, name)
        }
    }

    /// Sessions asks for whoever approves with the Companion CLI, whose hook
    /// nobody can see without the folder, and like Settings for the notebook
    /// next to Claude's logs. Neither asks after "Not now" to reading this Mac.
    func testWhereTheFolderIsAskedFor() throws {
        let sessions = try Self.source("CLI Pulse Bar/SessionsTab.swift")
        XCTAssertTrue(sessions.contains("if needsClaudeFolder { claudeFolderLine }"))
        XCTAssertTrue(sessions.contains("guard !claudeFolderDismissed, state.mayReadThisMac else { return false }"))
        XCTAssertTrue(sessions.contains("return (companionApproves && ClaudeFolder.isMissing)"))
        XCTAssertTrue(sessions.contains("|| (privacy.sessionNotebook && ClaudeFolder.onlyLogsGranted)"))
        XCTAssertTrue(sessions.contains("onNotNow: { claudeFolderDismissed = true })"))
        let settings = try Self.source("CLI Pulse Bar/GeneralSection.swift")
        XCTAssertTrue(settings.contains("state.mayReadThisMac, ClaudeFolder.onlyLogsGranted {"))
        for file in [sessions, settings] {
            XCTAssertTrue(file.contains(
                "MacSetupController.shared.chooseFolder(.directory(ClaudeFolder.directory), state.setupActions())"))
        }
    }

    // MARK: - The approval hook

    /// The App Store build's `NSHomeDirectory()` is its container, where the
    /// settings never are. Outside the sandbox the two are one path, so a test
    /// run cannot tell them apart: the source is read too.
    func testTheHookIsLookedForInTheUsersOwnHome() throws {
        XCTAssertEqual(ClaudeHookDetector.defaultSettingsURL.path, realUserHome() + "/.claude/settings.json")
        let source = try Self.source("CLIPulseCore/Sources/CLIPulseCore/ClaudeHookDetector.swift")
        XCTAssertTrue(source.contains("URL(fileURLWithPath: realUserHome())"))
        XCTAssertFalse(source.contains("NSHomeDirectory()"))
    }

    /// Settings that cannot be read say nothing about the hook: no "Install
    /// hook" for one that may be there.
    func testWithoutTheFolderTheHookIsUnknown() {
        var reads = 0
        let read: () -> ClaudeHookDetector.Status = { reads += 1; return .settingsMissing }
        XCTAssertNil(AppState.approvalHookStatus(mayReadThisMac: true, mayReadSettings: { false }, read: read))
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(
            AppState.approvalHookStatus(mayReadThisMac: true, mayReadSettings: { true }, read: read), .settingsMissing)
        XCTAssertEqual(reads, 1)
        // After "Not now" to reading this Mac, the grant is not opened either.
        XCTAssertNil(AppState.approvalHookStatus(
            mayReadThisMac: false, mayReadSettings: { XCTFail("asked for the folder"); return true }, read: read))
        XCTAssertEqual(reads, 1)
    }

    /// Both reads of the status go through the rule above.
    func testNothingElseReadsTheHooksStatus() throws {
        let source = try Self.source("CLIPulseCore/Sources/CLIPulseCore/LocalSessionControlState.swift")
        XCTAssertEqual(source.components(separatedBy: "ClaudeHookDetector.currentStatus()").count - 1, 1)
        XCTAssertEqual(source.components(separatedBy: "claudeApprovalHookStatus = Self.approvalHookStatus(").count - 1, 2)
    }

    private static func source(_ path: String) throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }
}
#endif
