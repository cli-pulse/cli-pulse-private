#if os(macOS)
import Foundation

/// 1.66: the session notebook's sample for the QA renders
/// (`QARenderSurface.sessionNotebookStates`). Every folder, title, prompt,
/// answer and note here is made up.
public extension QARenderSnapshot {
    /// The workbench drawn from the sample: three projects (one with a
    /// worktree, a pull request and a session marked done), a session with no
    /// folder, and an automated one left out. Every state a card can be in,
    /// the reasons a session waits for (all but an interruption), and each
    /// kind of progress line.
    @MainActor
    static func sessionWorkbenchSample(
        now: Date, hidePersonalInfo: Bool = false, onlyWaiting: Bool = false
    ) -> SessionWorkbench {
        SessionWorkbench.make(
            digests: sessionNotebookDigests(now: now),
            options: .init(
                onlyWaiting: onlyWaiting, hidePersonalInfo: hidePersonalInfo,
                numbers: ProjectNameNumbers(numbersByName: ["demo-app": 1, "sample-service": 2])),
            note: { key, _ in sessionNotebookNotes[key] ?? .init() },
            projectNote: { sessionNotebookProjectNotes[$0] ?? "" },
            folderExists: { _ in true })
    }

    /// The card the render opens, to show the last prompt, the last answer
    /// and the usage.
    static var sessionWorkbenchExpandedCards: Set<String> {
        [SessionWorkbench.opaqueID("s-", "claude:sample-demo-app/a1")]
    }

    /// The project whose sessions marked done the render opens.
    static var sessionWorkbenchOpenDone: Set<String> {
        [SessionWorkbench.opaqueID("p-", "/Users/sample/Projects/demo-app")]
    }

    /// The expanded card's usage today.
    static func sessionWorkbenchUsageSample(now: Date) -> [CostUsageScanResult.SessionEntry] {
        [CostUsageScanResult.SessionEntry(
            provider: ProviderKind.claude.rawValue, session: "claude:sample-demo-app/a1",
            date: DayKey.string(from: now), model: "claude-sonnet-4-5",
            inputTokens: 42_000, cachedTokens: 1_250_000, outputTokens: 18_400, costUSD: 3.42)]
    }

    /// What `hide-personal-info-session-notebook` looks for: every title,
    /// first prompt, branch, last prompt, answer, summary, pull-request link,
    /// folder and session key of the sample, each project's folder name,
    /// every note, and "/Users/". Not anything shorter than five characters
    /// (the branch "main" is a word).
    static func sessionNotebookPersonalStrings(now: Date) -> [String] {
        var found: Set<String> = ["/Users/"]
        func add(_ value: String?) {
            guard let value, value.count >= 5 else { return }
            found.insert(value)
        }
        for digest in sessionNotebookDigests(now: now) {
            for value in [digest.title, digest.firstPrompt, digest.branch, digest.lastUserInput, digest.lastAssistantText,
                          digest.compactSummaryHead, digest.prURL, digest.cwd, digest.key] {
                add(value)
            }
            add(digest.cwd.map { ($0 as NSString).lastPathComponent })
        }
        sessionNotebookNotes.values.forEach { add($0.nextStep) }
        sessionNotebookProjectNotes.values.forEach { add($0) }
        return found.sorted()
    }

    private static let sessionNotebookNotes: [String: SessionNotebook.SessionNote] = [
        "claude:sample-demo-app/a1": .init(nextStep: "Answer the cache question", pinned: true),
        "claude:sample-demo-app/a2": .init(nextStep: "Wait for CI, then merge"),
        "claude:sample-demo-app/a4": .init(nextStep: "Done: shipped in 2.3.1", done: true),
    ]

    private static let sessionNotebookProjectNotes: [String: String] = [
        "/Users/sample/Projects/demo-app": "Release candidate on Friday. Keep the API frozen until then.",
    ]

    private static func sessionNotebookDigests(now: Date) -> [SessionDigest] {
        func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
        let app = "/Users/sample/Projects/demo-app"
        let service = "/Users/sample/Projects/sample-service"
        return [
            SessionDigest(
                key: "claude:sample-demo-app/a1", aliasKeys: [], tool: .claude, sessionId: "a1",
                title: "Add offline mode to the sync engine", titleSource: .customTitle,
                cwd: app, originalCwd: app, branch: "feat/offline-sync",
                lastUserInput: "Use the existing cache layer; don't add a new dependency.",
                lastAssistantText: "Should the cache expire after 24 hours, or keep entries until the next sync?",
                state: .needsYou, stateSince: ago(3), waitReason: .question, lastActivity: ago(3),
                contextTokens: 142_000, contextWindow: 200_000, origin: .terminal, logPaths: []),
            SessionDigest(
                key: "claude:sample-demo-app/a2", aliasKeys: [], tool: .claude, sessionId: "a2",
                title: "Fix the login redirect loop", titleSource: .customTitle,
                firstPrompt: "The login page redirects forever.",
                cwd: app + "/.claude/worktrees/fix-login", originalCwd: app + "/.claude/worktrees/fix-login",
                branch: "fix/login-redirect",
                lastUserInput: "Open a pull request when the tests pass.",
                lastAssistantText: "Opened the pull request; CI is running.",
                prURL: "https://github.com/sample/demo-app/pull/128",
                state: .working, stateSince: ago(1), lastActivity: ago(1),
                contextTokens: 64_000, contextWindow: 200_000, origin: .terminal, logPaths: []),
            SessionDigest(
                key: "claude:sample-demo-app/a3", aliasKeys: [], tool: .claude, sessionId: "a3",
                title: "Write migration tests", titleSource: .customTitle,
                cwd: app, branch: "main",
                lastUserInput: "Run the migration tests against a fresh database.",
                lastAssistantText: "Running the test suite now.",
                state: .toolOrApproval, stateSince: ago(6), lastActivity: ago(6),
                contextTokens: 88_000, contextWindow: 200_000, origin: .terminal, logPaths: []),
            SessionDigest(
                key: "claude:sample-demo-app/a4", aliasKeys: [], tool: .claude, sessionId: "a4",
                title: "Bump dependencies", titleSource: .firstPrompt,
                cwd: app, branch: "chore/deps",
                lastUserInput: "Update the minor versions only.",
                lastAssistantText: "Updated eleven packages; the build is green.",
                state: .ended, stateSince: ago(2 * 1_440), lastActivity: ago(2 * 1_440),
                origin: .terminal, logPaths: []),
            SessionDigest(
                key: "claude:sample-demo-app/a5", aliasKeys: [], tool: .claude, sessionId: "a5",
                title: "Remove the old feature flags", titleSource: .customTitle,
                cwd: app, branch: "chore/feature-flags",
                lastUserInput: "Remove the flags that are on for everyone.",
                lastAssistantText: "Three flags are on for everyone. I'll delete their files next.",
                state: .needsYou, stateSince: ago(8), waitReason: .approval, lastActivity: ago(8),
                contextTokens: 52_000, contextWindow: 200_000, origin: .terminal, logPaths: []),
            SessionDigest(
                key: "codex:b1", aliasKeys: [], tool: .codex, sessionId: "b1",
                title: "Investigate slow queries", titleSource: .threadName,
                cwd: service, branch: "perf/query-plan",
                lastUserInput: "Find out why the report query takes nine seconds.",
                lastAssistantText: "The connection to the database was refused.",
                state: .errored, stateSince: ago(12), waitReason: .error, lastActivity: ago(12),
                contextTokens: 31_000, origin: .desktop, logPaths: []),
            SessionDigest(
                key: "claude:sample-service/b2", aliasKeys: [], tool: .claude, sessionId: "b2",
                title: "Billing refactor", titleSource: .customTitle,
                cwd: service, branch: "refactor/billing",
                lastUserInput: "Carry on.",
                lastAssistantText: "Moved the invoice code into its own module.",
                compactSummaryHead: "Split the billing module into three services; left to do: the webhook handler and its tests.",
                state: .idle, stateSince: ago(50), lastActivity: ago(50),
                contextTokens: 23_000, contextWindow: 200_000, origin: .terminal, logPaths: []),
            SessionDigest(
                key: "codex:c1", aliasKeys: [], tool: .codex, sessionId: "c1",
                lastUserInput: "Summarise yesterday's error log.",
                lastAssistantText: "Three errors, all from the same timeout in the export job.",
                state: .needsYou, stateSince: ago(180), waitReason: .finished, lastActivity: ago(180),
                origin: .terminal, logPaths: []),
            SessionDigest(
                key: "codex:d1", aliasKeys: [], tool: .codex, sessionId: "d1",
                title: "Nightly dependency check", titleSource: .threadName,
                cwd: app, state: .ended, stateSince: ago(600), lastActivity: ago(600),
                origin: .automated, logPaths: []),
        ]
    }
}
#endif
