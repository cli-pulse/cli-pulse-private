#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// The workbench is built again on every redraw of the notebook (every 30
/// seconds, and each time the feed publishes). These build it from 500
/// made-up sessions across 60 project folders that exist on disk, a seventh
/// of them in worktrees, and say how long that takes.
final class SessionWorkbenchScaleTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("workbench-scale-\(UUID().uuidString)", isDirectory: true)
        for project in 0..<60 {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("p\(project)/.claude/worktrees/w", isDirectory: true),
                withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func digests(_ count: Int) -> [SessionDigest] {
        let now = Date()
        let states: [SessionDigestState] = [.working, .needsYou, .toolOrApproval, .idle, .ended, .errored]
        return (0..<count).map { index in
            let project = root.appendingPathComponent("p\(index % 60)").path
            let cwd = index % 7 == 0 ? project + "/.claude/worktrees/w" : project
            let tool: SessionDigest.Tool = index.isMultiple(of: 2) ? .claude : .codex
            return SessionDigest(
                key: "\(tool.rawValue):s\(index)", aliasKeys: index % 5 == 0 ? ["\(tool.rawValue):old\(index)"] : [],
                tool: tool, sessionId: "s\(index)",
                title: "Session \(index)", titleSource: .customTitle,
                cwd: cwd, originalCwd: cwd, branch: "branch-\(index)",
                lastUserInput: "Prompt \(index)", lastAssistantText: "Answer \(index)",
                prURL: index % 9 == 0 ? "https://github.com/sample/app/pull/\(index)" : nil,
                state: states[index % states.count],
                stateSince: now.addingTimeInterval(-Double(index) * 60),
                lastActivity: now.addingTimeInterval(-Double(index) * 60),
                contextTokens: 10_000 + index, contextWindow: 200_000,
                origin: index % 11 == 0 ? .automated : .terminal, logPaths: [])
        }
    }

    /// Seconds per build, the best of five, so a busy machine's one slow run
    /// doesn't count.
    private func secondsPerBuild(
        _ digests: [SessionDigest], options: SessionWorkbench.Options, folderExists: @escaping (String) -> Bool
    ) -> Double {
        var best = Double.infinity
        for _ in 0..<5 {
            let clock = ContinuousClock()
            let elapsed = clock.measure {
                _ = SessionWorkbench.make(
                    digests: digests, options: options,
                    note: { key, _ in key.hasSuffix("0") ? .init(nextStep: "Next", pinned: true) : .init() },
                    projectNote: { _ in "" },
                    folderExists: folderExists)
            }
            best = min(best, Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)
        }
        return best
    }

    /// The bound is far above what was measured (about 20 ms per build in a
    /// debug build on an M1 Pro, 2026-12-08, with or without folders checked
    /// on disk): it is there to catch work that grows with the square of the
    /// sessions, not to time a shared CI runner.
    func testFiveHundredSessionsAreBuiltWellWithinARedraw() {
        let sessions = digests(500)
        let checked = secondsPerBuild(sessions, options: .init(), folderExists: { _ in true })
        let onDisk = secondsPerBuild(sessions, options: .init(), folderExists: SessionWorkbench.folderExists)
        let hidden = secondsPerBuild(
            sessions, options: .init(hidePersonalInfo: true, numbers: ProjectNameNumbers(numbersByName: [:])),
            folderExists: { _ in true })
        // The most a filter costs: a word that is nowhere is looked for
        // everywhere.
        let filtered = secondsPerBuild(sessions, options: .init(query: "nowhere"), folderExists: { _ in true })
        print(String(format: "workbench, 500 sessions: %.1f ms; folders checked on disk %.1f ms; hidden %.1f ms; filtered %.1f ms",
                     checked * 1000, onDisk * 1000, hidden * 1000, filtered * 1000))
        XCTAssertLessThan(checked, 0.25)
        XCTAssertLessThan(onDisk, 0.5)
        XCTAssertLessThan(hidden, 0.25)
        XCTAssertLessThan(filtered, 0.25)
    }

    /// Building from twice the sessions takes about twice as long, not four
    /// times.
    func testTheBuildGrowsWithTheSessionsNotTheirSquare() {
        let small = secondsPerBuild(digests(250), options: .init(), folderExists: { _ in true })
        let large = secondsPerBuild(digests(1_000), options: .init(), folderExists: { _ in true })
        print(String(format: "workbench: 250 sessions %.2f ms, 1,000 sessions %.2f ms", small * 1000, large * 1000))
        XCTAssertLessThan(large, max(small, 0.001) * 10, "4× the sessions in under 10× the time")
    }
}
#endif
