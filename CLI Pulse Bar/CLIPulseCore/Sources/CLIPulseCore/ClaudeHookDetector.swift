#if os(macOS)
import Foundation

/// Phase 3 Iter 2B follow-up — detect whether the local
/// `~/.claude/settings.json` has CLI Pulse's PermissionRequest hook
/// wired up. Used by the Sessions tab to surface a subtle "approval
/// hook not wired" banner when the helper supports structured
/// approvals (advertises `capabilities.approvals == true`) but
/// Claude itself isn't pointing at the helper's hook script — in
/// that state, Claude shows its native PTY permission prompt
/// (`1. Yes, continue` chat text) instead of firing
/// `hook_create_approval`, and the macOS app's structured Approve /
/// Reject controls never light up.
///
/// This file is **read-only**. The actual `install-claude-hook`
/// flow lives on the Python helper side (idempotent JSON merge in
/// `permissions_diagnose.install_claude_hook`); the Swift surface
/// shows the detection + a copy-pasteable CLI command and lets the
/// user run it from their terminal where the helper checkout
/// already lives.
public enum ClaudeHookDetector {

    /// Detection states that drive the Sessions banner.
    public enum Status: Sendable, Equatable {
        /// Settings file present, parsed cleanly, contains a
        /// PermissionRequest hook whose command points at our
        /// helper script. Banner suppressed.
        case wired
        /// Settings file present + parses cleanly, with no entry of ours.
        case notWired
        /// An entry of ours is there, but Claude cannot use it for every tool
        /// call: only one of the two events, a narrower matcher, the legacy flat
        /// shape, or a command that cannot run. Installing again replaces it.
        case stale
        /// Settings file is missing entirely. Same banner as
        /// `notWired` (the install command handles the create
        /// case), but the diagnostic message can mention "no
        /// settings file yet" for clarity.
        case settingsMissing
        /// Settings file exists but couldn't be parsed (malformed
        /// JSON / non-object root / unreadable). Banner asks the
        /// user to fix the file by hand — the install CLI also
        /// refuses to overwrite a malformed file.
        case parseError(ParseProblem)
    }

    /// Why the settings file could not be used. Typed rather than a ready-made
    /// sentence: the banner around it is localized, and an English
    /// "settings.json is not valid JSON" sat between a Chinese title and a
    /// Chinese hint.
    public enum ParseProblem: Sendable, Equatable {
        /// `reason` is the system's own description of the read failure.
        case unreadable(path: String, reason: String)
        case invalidJSON(fileName: String)
        case rootNotObject(fileName: String)

        /// The sentence the banner shows, in the UI language.
        public var localizedText: String {
            switch self {
            case .unreadable(let path, _): return L10n.sessions.hookSettingsUnreadable(path)
            case .invalidJSON(let fileName): return L10n.sessions.hookSettingsInvalidJSON(fileName)
            case .rootNotObject(let fileName): return L10n.sessions.hookSettingsRootNotObject(fileName)
            }
        }

        /// Technical detail to show beneath the sentence, when there is any.
        public var technicalDetail: String? {
            if case .unreadable(_, let reason) = self, !reason.isEmpty { return reason }
            return nil
        }
    }

    /// Marker the helper writes into the hook command at install
    /// time. Unique enough that no other PermissionRequest hook
    /// would match (matches `helper/permissions_diagnose.py
    /// install_claude_hook`).
    public static let helperHookMarker = "remote-approval-hook --provider claude"

    /// Default path checked, in the user's own home and not in the
    /// App Store build's container. That build can read it only with
    /// a grant for the folder (`ClaudeFolder.mayReadSettings`), which
    /// the caller asks about.
    public static let defaultSettingsURL: URL = {
        URL(fileURLWithPath: realUserHome())
            .appendingPathComponent(".claude")
            .appendingPathComponent("settings.json")
    }()

    /// Read the user's `~/.claude/settings.json` and report the
    /// hook-wired status. Synchronous + cheap; the macOS UI
    /// re-runs it from the Sessions `.task` polling loop.
    public static func currentStatus(at url: URL? = nil) -> Status {
        let location = url ?? defaultSettingsURL
        // Missing file is a common case (fresh install, never set
        // up Claude permissions). Don't surface as error.
        guard FileManager.default.fileExists(atPath: location.path) else {
            return .settingsMissing
        }
        let data: Data
        do {
            data = try Data(contentsOf: location)
        } catch {
            return .parseError(.unreadable(path: location.path, reason: error.localizedDescription))
        }
        guard let raw = try? JSONSerialization.jsonObject(with: data) else {
            return .parseError(.invalidJSON(fileName: location.lastPathComponent))
        }
        guard let dict = raw as? [String: Any] else {
            return .parseError(.rootNotObject(fileName: location.lastPathComponent))
        }
        guard let hooks = dict["hooks"] as? [String: Any] else {
            return .notWired
        }
        // M1: CLI Pulse now wires BOTH events — PermissionRequest (fires only
        // when a permission dialog would show) AND PreToolUse (fires for EVERY
        // tool call, the always-present lever a broad allowlist otherwise
        // suppresses). "Fully wired" requires the canonical entry in BOTH; if
        // only one is present (e.g. an install from an older helper that wrote
        // only PermissionRequest), report `.stale`: a re-install auto-heals to
        // both events.
        let bothWired = Self.wiredEvents.allSatisfy { event in
            Self.eventHasCanonicalCliPulseEntry(hooks, event: event)
        }
        if bothWired { return .wired }
        return Self.wiredEvents.contains { Self.eventHasAnyCliPulseEntry(hooks, event: $0) }
            ? .stale : .notWired
    }

    /// True iff `hooks[event]` holds our marker in any shape the helper's
    /// uninstall removes: a nested hook, or the legacy flat command.
    static func eventHasAnyCliPulseEntry(_ hooks: [String: Any], event: String) -> Bool {
        let entries = (hooks[event] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
        return entries.contains { entry in
            (entry["hooks"] as? [Any] ?? [entry]).contains {
                (($0 as? [String: Any])?["command"] as? String)?.contains(Self.helperHookMarker) == true
            }
        }
    }

    /// Companion CLI 1.33.0 and earlier installed commands Python cannot run:
    /// `python3 <compiled helper> …`, or, from its own command line, a `.py` in
    /// `_internal` that the package does not contain. `python3 <….py> …` (a
    /// source checkout) and a command that starts the helper itself are fine.
    static func canRun(_ command: String) -> Bool {
        guard let marker = command.range(of: Self.helperHookMarker) else { return false }
        let program = command[..<marker.lowerBound].trimmingCharacters(in: CharacterSet(charactersIn: " '\""))
        return !command.hasPrefix("python3 ")
            || (program.hasSuffix(".py") && !program.hasSuffix("/_internal/cli_pulse_helper.py"))
    }

    /// Events CLI Pulse wires the approval hook into (matches the helper-side
    /// `_CLI_PULSE_HOOK_EVENTS`).
    static let wiredEvents = ["PermissionRequest", "PreToolUse"]

    /// True iff `hooks[event]` contains our CANONICAL entry: an outer
    /// `matcher: ""` (match-all) whose nested `hooks` array carries our marker.
    /// Mirrors the helper-side `install_claude_hook` detection.
    static func eventHasCanonicalCliPulseEntry(_ hooks: [String: Any], event: String) -> Bool {
        guard let entries = hooks[event] as? [[String: Any]] else {
            return false
        }
        // Probe both schema shapes AND check matcher canonicality
        // (mirrors the helper-side `install_claude_hook` detection):
        //
        //   - **Current canonical (matcher: "" + nested hooks)**:
        //     each entry is `{"matcher": "", "hooks":
        //     [{"type":"command","command":"..."}]}`. The empty
        //     matcher means "fire on every PermissionRequest" —
        //     this is the only shape that lets CLI Pulse intercept
        //     ALL tool permission prompts (Bash + Read + Write +
        //     …). Walk the inner `hooks` array, and only count it
        //     when the outer `matcher` is the canonical empty
        //     string.
        //   - **Narrower matcher (`matcher: "Bash"` etc.)**: same
        //     nested-hooks structure but the matcher only fires
        //     for one tool family, leaving the rest of structured
        //     approvals broken. Codex iter6 finding: never report
        //     this as `.wired` — re-running install auto-heals
        //     the narrower matcher into canonical match-all.
        //   - **Legacy flat command (no matcher wrapper)**: each
        //     entry is `{"type":"command","command":"..."}`. Older
        //     versions of this codebase wrote this shape; Claude
        //     Code's current `/doctor` rejects it
        //     (`hooks.PermissionRequest.0.hooks: Expected array,
        //     but received undefined`). Not `.wired` either.
        //
        // Detection rule: only entries whose outer `matcher` is
        // exactly the empty string AND whose nested `hooks` array
        // contains our marker count as `.wired`. Anything else is
        // silently dead from Claude Code's runtime point of view,
        // so reporting it as wired would mislead the user.
        return entries.contains { entry in
            // Canonical match-all matcher is exactly `""`. A
            // missing key, `nil`, or any non-empty string is
            // non-canonical.
            guard let matcher = entry["matcher"] as? String,
                  matcher.isEmpty else {
                return false
            }
            guard let inner = entry["hooks"] as? [[String: Any]] else {
                return false
            }
            return inner.contains { h in
                if let command = h["command"] as? String {
                    return Self.canRun(command)
                }
                return false
            }
        }
    }

    /// CLI command the user runs once to install the hook (both events). The
    /// `<helper-path>` placeholder is filled in by the user; we
    /// don't try to discover the helper checkout from inside the
    /// sandboxed Mac app (it can live anywhere the user cloned
    /// `cli-pulse-private`).
    ///
    /// The Sessions banner offers a `Copy command` button that
    /// puts this exact string on the clipboard.
    public static let installCommandTemplate: String =
        "python3 <path-to-helper>/cli_pulse_helper.py remote-approvals install-claude-hook"

    /// CLI command to REMOVE the hooks (both events), preserving the user's own
    /// hooks. Mirrors the helper `uninstall-claude-hook` subcommand + the
    /// `uninstall_claude_hook` UDS verb.
    public static let uninstallCommandTemplate: String =
        "python3 <path-to-helper>/cli_pulse_helper.py remote-approvals uninstall-claude-hook"
}

/// Which approval-hook banner the Sessions tab shows.
///
/// The hook in `~/.claude/settings.json` can only bring the permission requests
/// of sessions CLI Pulse started to the app: Claude started elsewhere has no
/// session for CLI Pulse to answer, and the hook stays silent there. Who answers
/// on the helper socket decides whether it is needed at all:
/// - the built-in agent gives each session it starts its own hook
///   (`claude --settings`), so the installed one adds nothing;
/// - the Companion CLI gives its sessions none, so they depend on the installed
///   one. The command a compiled Companion installs runs from
///   `companionHookFloor` on, so before that it is not offered.
public enum ApprovalHookBanner: Sendable, Equatable {
    /// Offer to install the hook, or to replace a stale entry.
    case install
    /// The hook is installed and in use.
    case installed
    /// An entry of ours is there that nothing needs: offer to remove it.
    case notNeeded
    /// The hook is needed, and the settings file can't be read.
    case fixSettings

    /// The first Companion CLI whose installed hook command runs.
    public static let companionHookFloor = "1.34.0"

    public static func due(
        status: ClaudeHookDetector.Status?,
        helperIsBuiltIn: Bool,
        helperVersion: String
    ) -> ApprovalHookBanner? {
        guard !helperIsBuiltIn else {
            return status == .wired || status == .stale ? .notNeeded : nil
        }
        let installRuns = HelperInstaller.compareVersions(helperVersion, companionHookFloor) >= 0
        switch status {
        case .none: return nil
        case .wired: return .installed
        case .stale: return installRuns ? .install : .notNeeded
        case .notWired, .settingsMissing: return installRuns ? .install : nil
        case .parseError: return installRuns ? .fixSettings : nil
        }
    }
}
#endif
