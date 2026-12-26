#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 1.68: Claude figures read from the snapshot file are not saved to it again.
///
/// The resolver keeps every strategy's figures in that file, for the runs that
/// fail after it. The web strategy reads the same file while it is under ten
/// minutes old, and the resolver took that for new figures too: with a refresh
/// every few minutes the file never aged, so a sign-in that had expired was
/// never shown.
///
/// Every strategy is a stub, and the file is one in a temporary folder: these
/// tests must never save through the resolver's default, which writes this
/// Mac's real file. The entry uses no shared login, so no account file is read
/// or written either. The resolver's DEBUG trace (`diagnosticSummary`) still
/// looks at this Mac's own snapshot files, read only; no result here depends
/// on them.
final class ClaudeSnapshotSavingTests: XCTestCase {

    private var folder: URL!
    private var file: URL { folder.appendingPathComponent("claude_snapshot.json") }
    private let config = ProviderConfig(
        kind: .claude, accountID: UUID(uuidString: "5E5E5E5E-0000-4000-8000-000000001680")!,
        sharedCredentialFallbackDisabled: true)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-snapshot-saving-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    // MARK: - Stubs

    private struct Answering: ClaudeSourceStrategy {
        let sourceLabel: String
        let sourceType: SourceType
        let answer: ClaudeSnapshot
        init(_ sourceType: SourceType, label: String) {
            self.sourceType = sourceType
            sourceLabel = sourceType.rawValue
            answer = ClaudeSnapshot(sessionUsed: 30, weeklyUsed: 40, sourceLabel: label)
        }
        func isAvailable(config: ProviderConfig) -> Bool { true }
        func fetch(config: ProviderConfig) async throws -> ClaudeSnapshot { answer }
    }

    /// The OAuth strategy with a token Anthropic refuses.
    private struct Refused: ClaudeSourceStrategy {
        let sourceLabel = "oauth"
        let sourceType: SourceType = .oauth
        func isAvailable(config: ProviderConfig) -> Bool { true }
        func fetch(config: ProviderConfig) async throws -> ClaudeSnapshot {
            throw ClaudeStrategyError.httpError(status: 401, provider: "Claude")
        }
    }

    /// The web strategy without a session key: it has the file or nothing.
    private struct FileOnly: ClaudeSourceStrategy {
        let sourceLabel = "web"
        let sourceType: SourceType = .web
        let path: String
        private func read() -> ClaudeSnapshot? {
            ClaudeHelperContract.readSnapshot(
                maxAge: ClaudeHelperContract.maxSnapshotAge,
                sourceLabel: ClaudeWebStrategy.helperSnapshotLabel, candidatePaths: [path])
        }
        func isAvailable(config: ProviderConfig) -> Bool { read() != nil }
        func fetch(config: ProviderConfig) async throws -> ClaudeSnapshot {
            guard let snapshot = read() else { throw ClaudeStrategyError.noSessionKey }
            return snapshot
        }
    }

    private final class Saved: @unchecked Sendable {
        private let lock = NSLock()
        private var labels: [String] = []
        func add(_ snapshot: ClaudeSnapshot) { lock.withLock { labels.append(snapshot.sourceLabel) } }
        var all: [String] { lock.withLock { labels } }
    }

    /// The snapshot file with figures read `age` seconds ago.
    private func write(age: TimeInterval) throws {
        try Self.write(ClaudeSnapshot(sessionUsed: 30, weeklyUsed: 40, sourceLabel: "oauth"),
                       to: file, fetchedAt: Date().addingTimeInterval(-age))
    }

    private static func write(_ snapshot: ClaudeSnapshot, to file: URL, fetchedAt: Date) throws {
        try JSONSerialization.data(
            withJSONObject: ClaudeHelperContract.snapshotDictionary(snapshot, fetchedAt: fetchedAt)
        ).write(to: file, options: .atomic)
    }

    private func used(_ result: CollectorResult) -> [Int] {
        result.usage.tiers.map { $0.quota - $0.remaining }
    }

    // MARK: - Tests

    func test_figuresReadFromTheFileAreShownAndNotSavedAgain() async throws {
        let saved = Saved()
        let result = try await ClaudeSourceResolver(
            strategies: [Refused(), Answering(.web, label: ClaudeWebStrategy.helperSnapshotLabel)],
            cachedSnapshot: { nil }, saveSnapshot: { saved.add($0) }
        ).resolve(config: config)
        XCTAssertEqual(used(result), [30, 40])
        XCTAssertEqual(saved.all, [])
    }

    func test_figuresASourceAnsweredAreSavedOnce() async throws {
        for (type, label) in [(SourceType.oauth, "oauth"), (.cli, "cli-pty"), (.web, "web")] {
            let saved = Saved()
            _ = try await ClaudeSourceResolver(
                strategies: [Answering(type, label: label)],
                cachedSnapshot: { nil }, saveSnapshot: { saved.add($0) }
            ).resolve(config: config)
            XCTAssertEqual(saved.all, [label])
        }
    }

    /// A source that is refused in every run: the file's figures while they are
    /// young, then as the last ones known until they are a day old, then the
    /// failure. No run in between makes them younger. (With no source left to
    /// try, `ClaudeCollector.readiness` says why before any of this.)
    func test_aRefusedSignInIsShownOnceTheFiguresAreADayOld() async throws {
        let file = self.file
        let resolver = ClaudeSourceResolver(
            strategies: [Refused(), FileOnly(path: file.path)],
            cachedSnapshot: {
                ClaudeHelperContract.readSnapshot(
                    maxAge: ClaudeHelperContract.cacheSnapshotAge, sourceLabel: "cache", candidatePaths: [file.path])
            },
            // As the default does, on this file.
            saveSnapshot: { try? Self.write($0, to: file, fetchedAt: Date()) })

        for age: TimeInterval in [5 * 60, 11 * 60, 23 * 3_600] {
            try write(age: age)
            let before = try Data(contentsOf: file)
            for _ in 1...3 {
                let result = try await resolver.resolve(config: config)
                XCTAssertEqual(used(result), [30, 40], "\(age)")
            }
            XCTAssertEqual(try Data(contentsOf: file), before, "figures \(age) s old were stamped as new")
        }

        try write(age: 25 * 3_600)
        do {
            _ = try await resolver.resolve(config: config)
            XCTFail("figures more than a day old were shown")
        } catch {
            XCTAssertEqual(CollectorFailureCategory.categorize(error), .auth, "\(error)")
        }
    }
}
#endif
