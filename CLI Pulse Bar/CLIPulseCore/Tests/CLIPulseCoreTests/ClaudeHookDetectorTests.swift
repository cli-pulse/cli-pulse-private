import XCTest
@testable import CLIPulseCore

#if os(macOS)

/// Tests for `ClaudeHookDetector` — the Swift-side reader of
/// `~/.claude/settings.json` used to surface the "approval hook not
/// wired" banner in the Sessions tab.
///
/// The detector is read-only — actual mutation lives on the helper
/// Python side (`permissions_diagnose.install_claude_hook` with its
/// own test suite in `helper/test_permissions_diagnose.py`).
/// These tests verify the four states (`wired` / `notWired` /
/// `settingsMissing` / `parseError`) against tmp-dir fixtures so no
/// real `~/.claude/settings.json` is touched.
final class ClaudeHookDetectorTests: XCTestCase {

    private func tmpSettingsURL() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClaudeHookDetectorTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("settings.json")
    }

    func testReturnsSettingsMissingWhenFileAbsent() {
        let url = tmpSettingsURL()
        // Don't create it.
        XCTAssertEqual(ClaudeHookDetector.currentStatus(at: url), .settingsMissing)
    }

    func testReturnsNotWiredWhenHooksKeyMissing() throws {
        let url = tmpSettingsURL()
        let json = #"""
        {
          "permissions": { "allow": ["Bash(npm test:*)"] }
        }
        """#
        try json.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(ClaudeHookDetector.currentStatus(at: url), .notWired)
    }

    func testReturnsNotWiredWhenPermissionRequestArrayEmpty() throws {
        let url = tmpSettingsURL()
        let json = #"""
        {
          "hooks": { "PermissionRequest": [] }
        }
        """#
        try json.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(ClaudeHookDetector.currentStatus(at: url), .notWired)
    }

    func testReturnsNotWiredWhenOtherPermissionRequestHooksOnly() throws {
        let url = tmpSettingsURL()
        let json = #"""
        {
          "hooks": {
            "PermissionRequest": [
              { "type": "command", "command": "/usr/local/bin/audit-hook" }
            ]
          }
        }
        """#
        try json.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(ClaudeHookDetector.currentStatus(at: url), .notWired)
    }

    func testReturnsWiredWhenCliPulseHookPresentInMatcherShape() throws {
        // Current schema: outer entry has matcher + nested hooks
        // array. This is what `claude /doctor` validates against
        // and what `install_claude_hook` writes. Pre-fix the
        // detector matched the legacy flat shape; that surface
        // is now correctly reported as `.stale` (see
        // `testReturnsStaleForLegacyFlatSchemaEntry` below).
        // M1: wired requires the canonical entry in BOTH events.
        let url = tmpSettingsURL()
        let json = #"""
        {
          "hooks": {
            "PermissionRequest": [
              {
                "matcher": "",
                "hooks": [
                  {
                    "type": "command",
                    "command": "python3 /path/to/cli_pulse_helper.py remote-approval-hook --provider claude"
                  }
                ]
              }
            ],
            "PreToolUse": [
              {
                "matcher": "",
                "hooks": [
                  {
                    "type": "command",
                    "command": "python3 /path/to/cli_pulse_helper.py remote-approval-hook --provider claude"
                  }
                ]
              }
            ]
          }
        }
        """#
        try json.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(ClaudeHookDetector.currentStatus(at: url), .wired)
    }

    func testReturnsWiredWhenCliPulseHookCoexistsWithOtherHooks() throws {
        let url = tmpSettingsURL()
        let json = #"""
        {
          "hooks": {
            "PermissionRequest": [
              {
                "matcher": "Read",
                "hooks": [
                  { "type": "command", "command": "/usr/local/bin/audit-hook" }
                ]
              },
              {
                "matcher": "",
                "hooks": [
                  {
                    "type": "command",
                    "command": "python3 /Users/me/repo/helper/cli_pulse_helper.py remote-approval-hook --provider claude"
                  }
                ]
              }
            ],
            "PreToolUse": [
              {
                "matcher": "",
                "hooks": [
                  {
                    "type": "command",
                    "command": "python3 /Users/me/repo/helper/cli_pulse_helper.py remote-approval-hook --provider claude"
                  }
                ]
              }
            ]
          }
        }
        """#
        try json.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(ClaudeHookDetector.currentStatus(at: url), .wired)
    }

    func testReturnsStaleWhenOnlyPermissionRequestWired() throws {
        // M1: an install from an OLDER helper wrote only PermissionRequest (no
        // PreToolUse). That's degraded — PreToolUse is the always-present lever
        // — so report .stale: a re-install auto-heals both.
        let url = tmpSettingsURL()
        let json = #"""
        {
          "hooks": {
            "PermissionRequest": [
              {
                "matcher": "",
                "hooks": [
                  {
                    "type": "command",
                    "command": "python3 /p/cli_pulse_helper.py remote-approval-hook --provider claude"
                  }
                ]
              }
            ]
          }
        }
        """#
        try json.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(ClaudeHookDetector.currentStatus(at: url), .stale)
    }

    func testReturnsStaleWhenOnlyPreToolUseWired() throws {
        // Symmetric: PreToolUse present but PermissionRequest missing → stale.
        let url = tmpSettingsURL()
        let json = #"""
        {
          "hooks": {
            "PreToolUse": [
              {
                "matcher": "",
                "hooks": [
                  {
                    "type": "command",
                    "command": "python3 /p/cli_pulse_helper.py remote-approval-hook --provider claude"
                  }
                ]
              }
            ]
          }
        }
        """#
        try json.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(ClaudeHookDetector.currentStatus(at: url), .stale)
    }

    /// Codex iter6 finding: even when the inner command matches
    /// our marker, an entry whose outer `matcher` is narrower than
    /// the canonical `""` (match-all) only fires for that tool
    /// family — Read/Write/etc. PermissionRequests fall through to
    /// Claude's native PTY prompt and the structured approval
    /// flow stays broken for everything except Bash. Detector
    /// must report `.stale`, never `.wired`;
    /// re-running install auto-heals the narrower matcher.
    func testReturnsStaleWhenMatcherIsNarrower() throws {
        let url = tmpSettingsURL()
        let json = #"""
        {
          "hooks": {
            "PermissionRequest": [
              {
                "matcher": "Bash",
                "hooks": [
                  {
                    "type": "command",
                    "command": "python3 /path/to/cli_pulse_helper.py remote-approval-hook --provider claude"
                  }
                ]
              }
            ]
          }
        }
        """#
        try json.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(
            ClaudeHookDetector.currentStatus(at: url), .stale,
            "narrower matcher with our marker must NOT count as wired; re-install must auto-heal to match-all"
        )
    }

    /// Defence-in-depth: if `matcher` key is absent entirely, the
    /// entry is non-canonical even though Claude Code may still
    /// accept it (treating absent matcher as match-all in some
    /// versions). We refuse to bless any shape but the explicit
    /// canonical one to keep the install-vs-detect contract tight.
    func testReturnsStaleWhenMatcherKeyMissing() throws {
        let url = tmpSettingsURL()
        let json = #"""
        {
          "hooks": {
            "PermissionRequest": [
              {
                "hooks": [
                  {
                    "type": "command",
                    "command": "python3 /path/to/cli_pulse_helper.py remote-approval-hook --provider claude"
                  }
                ]
              }
            ]
          }
        }
        """#
        try json.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(
            ClaudeHookDetector.currentStatus(at: url), .stale,
            "missing matcher key is non-canonical and must NOT count as wired"
        )
    }

    /// Codex iter5 finding: the legacy flat schema is silently
    /// rejected by Claude Code's runtime validator (`/doctor`
    /// reports `Expected array, but received undefined`). The
    /// detector must report this as `.stale` — re-running install
    /// auto-heals legacy entries into the matcher-shape.
    func testReturnsStaleForLegacyFlatSchemaEntry() throws {
        let url = tmpSettingsURL()
        let json = #"""
        {
          "hooks": {
            "PermissionRequest": [
              {
                "type": "command",
                "command": "python3 /path/to/cli_pulse_helper.py remote-approval-hook --provider claude"
              }
            ]
          }
        }
        """#
        try json.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(
            ClaudeHookDetector.currentStatus(at: url), .stale,
            "legacy flat schema is rejected by Claude Code at runtime; detector must NOT report it as wired"
        )
    }

    /// Companion CLI 1.33.0 and earlier installed `python3 <compiled helper>`, or
    /// a `.py` that is not in the package: both fail on every call, so never
    /// `.wired`. The helper itself, and `python3` on a source checkout, run.
    func testACommandPythonCannotRunIsStale() throws {
        for (program, expected) in [
            ("python3 /Users/me/Library/CLI-Pulse-Helper/cli_pulse_helper", ClaudeHookDetector.Status.stale),
            ("python3 '/Users/me/a b/cli_pulse_helper'", .stale),
            ("python3 /Users/me/Library/CLI-Pulse-Helper/_internal/cli_pulse_helper.py", .stale),
            ("/Users/me/Library/CLI-Pulse-Helper/cli_pulse_helper", .wired),
            ("'/Applications/CLI Pulse.app/Contents/Helpers/cli_pulse_helper'", .wired),
            ("python3 '/Users/me/a b/cli_pulse_helper.py'", .wired),
        ] {
            let url = tmpSettingsURL()
            let entry: [String: Any] = ["matcher": "", "hooks": [
                ["type": "command", "command": "\(program) remote-approval-hook --provider claude"]]]
            let settings = ["hooks": ["PermissionRequest": [entry], "PreToolUse": [entry]]]
            try JSONSerialization.data(withJSONObject: settings).write(to: url)
            XCTAssertEqual(ClaudeHookDetector.currentStatus(at: url), expected, program)
        }
    }

    // MARK: - Which banner is due

    private func banner(_ status: ClaudeHookDetector.Status?, builtIn: Bool, _ version: String) -> ApprovalHookBanner? {
        ApprovalHookBanner.due(status: status, helperIsBuiltIn: builtIn, helperVersion: version)
    }

    /// The built-in agent gives its sessions their own hook: no install is
    /// offered, and an entry that is there can only be removed.
    func testWithTheBuiltInAgentTheHookIsOnlyEverRemoved() {
        for version in ["1.33.0", "1.34.0"] {
            XCTAssertNil(banner(.notWired, builtIn: true, version))
            XCTAssertNil(banner(.settingsMissing, builtIn: true, version))
            XCTAssertNil(banner(.parseError(.invalidJSON(fileName: "settings.json")), builtIn: true, version))
            XCTAssertEqual(banner(.wired, builtIn: true, version), .notNeeded)
            XCTAssertEqual(banner(.stale, builtIn: true, version), .notNeeded)
        }
    }

    /// A Companion before 1.34.0 (or too old to say) installs a command that
    /// cannot run, so it is not offered. A hook that does run is in use.
    func testACompanionWhoseInstallCannotRunIsNotOfferedIt() {
        for version in ["1.33.0", ""] {
            XCTAssertNil(banner(.notWired, builtIn: false, version))
            XCTAssertNil(banner(.settingsMissing, builtIn: false, version))
            XCTAssertNil(banner(.parseError(.invalidJSON(fileName: "settings.json")), builtIn: false, version))
            XCTAssertEqual(banner(.stale, builtIn: false, version), .notNeeded)
            XCTAssertEqual(banner(.wired, builtIn: false, version), .installed)
        }
    }

    func testACompanionThatNeedsTheHookIsOfferedIt() {
        for version in ["1.34.0", "1.35.2"] {
            XCTAssertEqual(banner(.notWired, builtIn: false, version), .install)
            XCTAssertEqual(banner(.settingsMissing, builtIn: false, version), .install)
            XCTAssertEqual(banner(.stale, builtIn: false, version), .install)
            XCTAssertEqual(banner(.wired, builtIn: false, version), .installed)
            XCTAssertEqual(banner(.parseError(.invalidJSON(fileName: "settings.json")), builtIn: false, version), .fixSettings)
        }
    }

    func testNoBannerWhileTheStatusIsUnknown() {
        XCTAssertNil(banner(nil, builtIn: true, "1.33.0"))
        XCTAssertNil(banner(nil, builtIn: false, "1.34.0"))
    }

    func testReturnsParseErrorOnInvalidJSON() throws {
        let url = tmpSettingsURL()
        try "{ not valid json".write(to: url, atomically: true, encoding: .utf8)
        if case .parseError = ClaudeHookDetector.currentStatus(at: url) {
            // ok
        } else {
            XCTFail("expected .parseError for invalid JSON")
        }
    }

    func testReturnsParseErrorOnNonObjectRoot() throws {
        let url = tmpSettingsURL()
        try #"["array", "not", "object"]"#.write(to: url, atomically: true, encoding: .utf8)
        if case .parseError = ClaudeHookDetector.currentStatus(at: url) {
            // ok
        } else {
            XCTFail("expected .parseError for non-object root")
        }
    }

    func testHelperHookMarkerStableContract() {
        // Marker pinned: the Python helper's `install_claude_hook`
        // matches on this exact substring (helper test
        // `test_install_claude_hook_replaces_stale_entry` pins
        // identical detection logic on the helper side). The two
        // halves can NEVER drift — keep this assertion simple +
        // strong enough that any future refactor breaks both
        // suites at once.
        XCTAssertEqual(
            ClaudeHookDetector.helperHookMarker,
            "remote-approval-hook --provider claude"
        )
    }

    func testInstallCommandTemplateNonEmpty() {
        // The Sessions banner copies this onto the clipboard. If
        // it ever turns into an empty string the user clicks "Copy
        // command" and gets nothing — pin the contract so tests
        // catch that.
        XCTAssertFalse(ClaudeHookDetector.installCommandTemplate.isEmpty)
        XCTAssertTrue(
            ClaudeHookDetector.installCommandTemplate.contains("install-claude-hook"),
            "install command must invoke the install-claude-hook subcommand"
        )
    }

    /// Codex review on 7528084 P3: the Status enum needs a
    /// distinct case for malformed settings.json. Regression-pin
    /// the case identity (vs `.notWired`) so a future refactor
    /// that conflates them gets caught in CI.
    func testParseErrorIsDistinctStateNotConflatedWithNotWired() throws {
        let url = tmpSettingsURL()
        try "{ broken".write(to: url, atomically: true, encoding: .utf8)
        let status = ClaudeHookDetector.currentStatus(at: url)
        // Pre-fix, malformed JSON could have been silently
        // mapped to `.notWired` (which would offer the install
        // button — which would then fail upstream because the
        // helper's install_claude_hook refuses to overwrite
        // malformed files). The fix surfaces parse errors as a
        // distinct UI state that drives a different banner
        // variant in SessionsTab.
        if case .parseError = status {
            // ok
        } else {
            XCTFail(".parseError must be distinct from .notWired/.wired/.settingsMissing")
        }
        XCTAssertNotEqual(status, .notWired)
        XCTAssertNotEqual(status, .wired)
        XCTAssertNotEqual(status, .settingsMissing)
    }

    /// Pin the parse-error message non-empty so the SessionsTab
    /// `approvalHookParseErrorMessage` always has something to
    /// render. Empty detail string would produce a blank line in
    /// the banner.
    func testParseErrorMessageNonEmpty() throws {
        let url = tmpSettingsURL()
        try "[\"not\", \"object\"]".write(to: url, atomically: true, encoding: .utf8)
        if case .parseError(let problem) = ClaudeHookDetector.currentStatus(at: url) {
            XCTAssertFalse(problem.localizedText.isEmpty,
                           "parse-error text must be non-empty for the banner to render usefully")
        } else {
            XCTFail("expected parseError for non-object root")
        }
    }

    /// The banner's middle line was an English sentence ("settings.json is not
    /// valid JSON") between a localized title and hint. Asserted under zh-Hans,
    /// where a broken lookup cannot hide behind English fallback copy.
    func testParseProblemsRenderInTheUILanguageAndKeepTheFileName() throws {
        let store = LocaleOverrideStore.shared
        let previous = store.override
        store.set("zh-Hans")
        defer { store.set(previous) }

        let invalid = tmpSettingsURL()
        try "{ not valid json".write(to: invalid, atomically: true, encoding: .utf8)
        XCTAssertEqual(ClaudeHookDetector.currentStatus(at: invalid), .parseError(.invalidJSON(fileName: "settings.json")))

        let array = tmpSettingsURL()
        try #"["array"]"#.write(to: array, atomically: true, encoding: .utf8)
        XCTAssertEqual(ClaudeHookDetector.currentStatus(at: array), .parseError(.rootNotObject(fileName: "settings.json")))

        XCTAssertEqual(ClaudeHookDetector.ParseProblem.invalidJSON(fileName: "settings.json").localizedText,
                       "settings.json 不是有效的 JSON")
        XCTAssertEqual(ClaudeHookDetector.ParseProblem.rootNotObject(fileName: "settings.json").localizedText,
                       "settings.json 的顶层不是 JSON 对象")
        XCTAssertNil(ClaudeHookDetector.ParseProblem.invalidJSON(fileName: "settings.json").technicalDetail)
    }

    /// An unreadable file (here: a directory where the file should be) shows a
    /// localized sentence with the path, and keeps the system's own reason as
    /// secondary detail rather than splicing it into the sentence.
    func testUnreadableSettingsKeepTheSystemReasonAsSecondaryDetail() throws {
        let store = LocaleOverrideStore.shared
        let previous = store.override
        store.set("zh-Hans")
        defer { store.set(previous) }

        let url = tmpSettingsURL()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        guard case .parseError(let problem) = ClaudeHookDetector.currentStatus(at: url),
              case .unreadable(let path, let reason) = problem else {
            return XCTFail("expected an unreadable parse problem")
        }
        XCTAssertEqual(path, url.path)
        XCTAssertEqual(problem.localizedText, "无法读取 \(url.path)")
        XCTAssertEqual(problem.technicalDetail, reason)
        XCTAssertFalse(problem.localizedText.contains(reason), "the system reason is spliced into the sentence")
    }
}

#endif
