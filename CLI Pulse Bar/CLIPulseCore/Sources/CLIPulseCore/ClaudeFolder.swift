#if os(macOS)
import Foundation

/// `~/.claude` for the App Store build: what was granted of it (1.68). Its
/// logs are in `projects`, which can be granted alone ("Claude Session Logs");
/// the live records that say Claude Code asks for approval, and the settings
/// with the approval hook, are beside it. Outside the sandbox nothing is
/// missing.
public enum ClaudeFolder {
    public static var directory: BookmarkManager.KnownDirectory { known("claude") }

    /// No grant covers the folder. Looks at saved grants, opens none.
    public static var isMissing: Bool {
        isMissing(isSandboxed: MASSandboxGate.isSandboxed) { BookmarkManager.hasGrant(covering: $0) }
    }

    /// The logs are granted, and what is beside them is not.
    public static var onlyLogsGranted: Bool {
        onlyLogsGranted(isSandboxed: MASSandboxGate.isSandboxed) { BookmarkManager.hasGrant(covering: $0) }
    }

    static func isMissing(isSandboxed: Bool, hasGrant: (String) -> Bool) -> Bool {
        isSandboxed && !hasGrant(directory.expandedPath)
    }

    static func onlyLogsGranted(isSandboxed: Bool, hasGrant: (String) -> Bool) -> Bool {
        isMissing(isSandboxed: isSandboxed, hasGrant: hasGrant) && hasGrant(known("claude-projects").expandedPath)
    }

    /// Whether `~/.claude/settings.json` can be read. Opens the grant: with a
    /// saved one that does not open, the file would only look as if it were
    /// not there.
    static func mayReadSettings() -> Bool {
        !MASSandboxGate.isSandboxed || SandboxFileAccess.grant(for: directory.expandedPath) == .open
    }

    private static func known(_ id: String) -> BookmarkManager.KnownDirectory {
        BookmarkManager.knownDirectories.first { $0.id == id }!
    }
}
#endif
