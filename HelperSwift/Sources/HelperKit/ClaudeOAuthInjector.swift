import Foundation

/// Reads the user's Claude Code SUBSCRIPTION sign-in from the file Claude Code
/// may keep, `~/.claude/.credentials.json`, so a managed `claude` session the
/// helper spawns runs on the user's plan (e.g. Max) instead of falling back to
/// "Claude API" pay-per-token.
///
/// Why hand anything over: `claude` reads the macOS Keychain item
/// `Claude Code-credentials` FIRST, and in the LaunchAgent-spawned context that
/// read did not reliably yield the subscription (seen 2026-06-20).
///
/// Why only a token with time left: claude puts an injected token before its
/// own sign-in and cannot renew it. An expired one gets the session refused
/// although claude's own sign-in may be good, and one that is about to expire
/// ends the session. Without a good one we hand over nothing, and claude uses
/// its own sign-in, which it renews itself.
///
/// The file is only read. We never renew the sign-in: its refresh token works
/// once, so a renewal by anyone but Claude Code can sign the user out. And the
/// Keychain item is never read here.
///
/// Injection uses an inherited file descriptor
/// (`CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR`) rather than a plain env var: the
/// env var would leak the Max bearer to every tool subprocess the agent runs
/// (and to same-user `ps eww`); the FD is read once by claude at startup.
///
/// Entirely best-effort: any failure returns nil and the caller leaves auth to
/// claude's own sign-in.
public enum ClaudeOAuthInjector {

    /// Exact env var Claude Code reads the token FD from. The name matters —
    /// `CLAUDE_CODE_OAUTH_TOKEN_FD` does NOT work (feedback_managed_claude_agy_auth).
    public static let fdEnvVar = "CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR"

    /// A token is handed over only while it has more than this left: the
    /// session cannot renew it, so this is how long it works at least.
    static let minimumTimeLeft: TimeInterval = 3600

    public static func credentialsFileURL(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        home.appendingPathComponent(".claude/.credentials.json")
    }

    // MARK: - Public entry point

    /// The stored subscription access token while it has more than
    /// `minimumTimeLeft`, else nil. A token whose end is unknown counts as
    /// expired (`epochToDate`).
    public static func resolveAccessToken(
        fileURL: URL = credentialsFileURL(),
        now: Date = Date(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        // A token the user set for the helper reaches the session with the
        // environment and is theirs to use: no second one beside it.
        guard (environment["CLAUDE_CODE_OAUTH_TOKEN"] ?? "").isEmpty,
              let creds = readCredentials(at: fileURL),
              let token = creds.accessToken, !token.isEmpty,
              creds.expiresAt.timeIntervalSince(now) > minimumTimeLeft
        else { return nil }
        return token
    }

    // MARK: - Credentials file

    struct Credentials {
        var accessToken: String?
        var expiresAt: Date
    }

    static func readCredentials(at url: URL) -> Credentials? {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let root = obj as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any]
        else { return nil }
        let rawExpiry = (oauth["expiresAt"] as? NSNumber)?.doubleValue
            ?? (oauth["expiresAt"] as? Double)
            ?? 0
        return Credentials(
            accessToken: oauth["accessToken"] as? String,
            expiresAt: epochToDate(rawExpiry)
        )
    }

    /// Claude Code writes `expiresAt` in MILLISECONDS, but some variants use
    /// seconds. Disambiguate by magnitude: a real expiry is "now-ish", so a value
    /// >= 1e12 is ms (1e12 s ≈ year 33658), else seconds. Misreading a seconds
    /// value as ms would land in 1970 and count a good token as expired.
    static func epochToDate(_ raw: Double) -> Date {
        guard raw > 0 else { return Date(timeIntervalSince1970: 0) }
        let seconds = raw >= 1_000_000_000_000 ? raw / 1000.0 : raw
        return Date(timeIntervalSince1970: seconds)
    }
}
