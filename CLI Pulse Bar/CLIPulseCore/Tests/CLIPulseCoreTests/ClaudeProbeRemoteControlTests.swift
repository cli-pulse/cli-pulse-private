#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// The Claude `/usage` probe must not open a Claude Code Remote Control
/// session. A probe that did would leave an empty session in the user's
/// claude.ai and Claude app for every background refresh (CodexBar #3651).
final class ClaudeProbeRemoteControlTests: XCTestCase {

    private var args: [String] { ClaudeCLIPTYStrategy.probeLaunchArguments }

    /// The value that follows `--settings`, parsed the way Claude Code parses it.
    private func settingsPassed() throws -> [String: Any] {
        let index = try XCTUnwrap(
            args.firstIndex(of: "--settings"),
            "the probe must pass its own --settings"
        )
        let value = try XCTUnwrap(
            args.indices.contains(index + 1) ? args[index + 1] : nil,
            "--settings needs a value"
        )
        let json = try XCTUnwrap(value.data(using: .utf8))
        return try XCTUnwrap(
            JSONSerialization.jsonObject(with: json) as? [String: Any],
            "--settings must be a JSON object, or Claude Code rejects the launch"
        )
    }

    func test_probeTurnsRemoteControlOffForItself() throws {
        let settings = try settingsPassed()
        // `false`, not absent and not `true`: an absent key falls back to the
        // user's own setting, or the account default, which is what this guards against.
        XCTAssertEqual(settings["remoteControlAtStartup"] as? Bool, false)
    }

    func test_probeSettingsChangeNothingElse() throws {
        // A flag-scope setting overrides the user's for this process. Anything
        // beyond these two keys would quietly change how their Claude Code
        // behaves inside the probe.
        let settings = try settingsPassed()
        XCTAssertEqual(Set(settings.keys), ["remoteControlAtStartup", "disableAllHooks"])
        XCTAssertEqual(settings["disableAllHooks"] as? Bool, true)
    }

    /// 2026-12-08: `--bare` never reads the claude.ai login, so `/usage` had
    /// no subscription to show and the probe never produced a number. Without
    /// it, `--safe-mode` keeps the user's plugins, hooks, MCP servers, skills
    /// and CLAUDE.md out of the probe while the login is read.
    func test_probeReadsTheLoginInSafeMode() {
        XCTAssertFalse(args.contains("--bare"), "bare mode never reads the claude.ai login")
        XCTAssertTrue(args.contains("--safe-mode"))
    }

    func test_existingProbeFlagsSurvive() {
        XCTAssertTrue(args.contains("--strict-mcp-config"))
        // `--allowed-tools` takes the empty string as its value; losing the
        // pair would hand the next flag to it as a tool list.
        let tools = args.firstIndex(of: "--allowed-tools")
        XCTAssertNotNil(tools)
        if let tools {
            XCTAssertEqual(args.indices.contains(tools + 1) ? args[tools + 1] : nil, "")
        }
    }

    /// With the login read, Claude Code reads its keychain item when the
    /// probe starts it. So the switches that keep CLI Pulse away from that
    /// item keep the probe from starting it, and so do a locked screen and the
    /// App Store sandbox.
    func test_probeStartsClaudeCodeOnlyWhereItsKeychainItemMayBeRead() {
        let may = ClaudeCLIPTYStrategy.mayStartClaudeCode
        XCTAssertTrue(may(false, false, false))
        XCTAssertTrue(may(false, false, nil))
        XCTAssertFalse(may(false, true, false), "Skip Claude Code keychain access / Strict privacy mode")
        XCTAssertFalse(may(false, false, true), "locked screen")
        XCTAssertFalse(may(true, false, false), "App Store sandbox")
    }

    /// And `fetch` asks it, with the live switches and screen, before the
    /// throttle can hand back a spawn.
    func test_fetchAsksBeforeItStartsClaudeCode() throws {
        let text = try probeSource()
        let gate = try XCTUnwrap(text.range(of: "guard Self.mayStartClaudeCode("))
        for argument in [
            "sandboxed: MASSandboxGate.isSandboxed,",
            "skipsClaudeKeychain: PrivacySettings.shared.skipsClaudeKeychainOnItsOwn,",
            "screenLocked: ClaudeSignInRenewal.liveScreenLocked()",
        ] {
            let found = try XCTUnwrap(text.range(of: argument), argument)
            XCTAssertLessThan(gate.lowerBound, found.lowerBound, argument)
        }
        XCTAssertEqual(text.components(separatedBy: "mayStartClaudeCode(").count - 1, 2,
                       "declared once, asked once")
        let decide = try XCTUnwrap(text.range(of: "switch await Self.throttle.decide()"))
        XCTAssertLessThan(gate.lowerBound, decide.lowerBound)
    }

    private func probeSource() throws -> String {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // CLIPulseCoreTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // CLIPulseCore
            .appendingPathComponent("Sources/CLIPulseCore/Collectors/Claude/ClaudeCLIPTYStrategy.swift")
        return try String(contentsOf: source, encoding: .utf8)
    }

    /// The constant is only worth testing if it is what gets launched. A second
    /// hand-written argument list in `capturePTY` would pass every test above
    /// and still launch the old command line.
    func test_ptyCaptureLaunchesTheseArguments() throws {
        let text = try probeSource()
        let launches = text.components(separatedBy: "proc.arguments =").count - 1
        XCTAssertEqual(launches, 1, "one launch line, so one argument list")
        XCTAssertTrue(text.contains("proc.arguments = Self.probeLaunchArguments"))
    }
}
#endif
