#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 1.65: `devices.collector_status` has one vocabulary and two writers
/// (`CollectorStatusReport`), and says what the last log scan found and who
/// wrote it.
final class CollectorStatusReportTests: XCTestCase {

    private static let outcomes: [ProviderKind: CollectorOutcome] = [
        .claude: .producedData,
        .codex: .notReady(.folderAccess),
        .cursor: .notReady(.needsCookie),
        .gemini: .failed(.network),
        .copilot: .disabled,
    ]

    func testBothWritersSendTheSameWordsAndSayWhoTheyAre() {
        let app = CollectorStatusReport.map(outcomes: Self.outcomes, scan: .found, writer: .app)
        XCTAssertEqual(app, [
            "Claude": "ok",
            "Codex": "not_ready_folder_access",
            "Cursor": "not_ready_needs_cookie",
            "Gemini": "failed_network",
            "Copilot": "disabled",
            "_scan": "scan_found",
            "_writer": "app",
        ])
        var helper = CollectorStatusReport.map(outcomes: Self.outcomes, scan: .found, writer: .helper)
        XCTAssertEqual(helper.removeValue(forKey: "_writer"), "helper")
        XCTAssertEqual(helper, app.filter { $0.key != "_writer" })
    }

    /// Nothing is claimed about a Mac that was not read.
    func testNoScanIsNoWord() {
        let map = CollectorStatusReport.map(outcomes: Self.outcomes, scan: nil, writer: .app)
        XCTAssertNil(map["_scan"])
        XCTAssertEqual(map.count, Self.outcomes.count + 1)
    }

    /// The reserved keys alone would replace a real row on the server, and
    /// count as a change to report (`CollectorRunner.shouldReportTelemetry`).
    func testWithoutOutcomesThereIsNothingToReport() {
        for writer in CollectorStatusReport.Writer.allCases {
            XCTAssertEqual(CollectorStatusReport.map(outcomes: [:], scan: .found, writer: writer), [:])
        }
    }

    /// `helper_report_app_version` (migrate_v0.71): a key of at most 32
    /// characters, 24 characters of a value, 64 entries by key, 4096 bytes.
    /// Past any of them something is dropped or cut without a word.
    func testAFullMapFitsWhatTheServerKeeps() {
        for word in LocalScanVerdict.allCases.map(\.rawValue) + CollectorStatusReport.Writer.allCases.map(\.rawValue) {
            XCTAssertLessThanOrEqual(word.count, CollectorOutcome.telemetryTokenStoredLength, word)
        }
        let longest = CollectorOutcome.notReady(.sharedCredentialTaken)
        for reason in CollectorNotReadyReason.allCases {
            XCTAssertLessThanOrEqual(
                CollectorOutcome.notReady(reason).telemetryToken.count, longest.telemetryToken.count, "use this one")
        }
        let full = CollectorStatusReport.map(
            outcomes: Dictionary(uniqueKeysWithValues: ProviderKind.offered.map { ($0, longest) }),
            scan: .folderAccessMissing, writer: .helper)
        XCTAssertEqual(full.count, ProviderKind.offered.count + 2)
        XCTAssertLessThanOrEqual(full.count, 64)
        XCTAssertLessThan(full.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count + 8 }, 4096)
        for key in full.keys { XCTAssertLessThanOrEqual(key.count, 32, key) }
        XCTAssertFalse(ProviderKind.allCases.contains { $0.rawValue.hasPrefix("_") },
                       "a provider's name could be taken for a reserved key")
    }

    // MARK: - The scan's word

    func testTheVerdict() {
        for needsFolderAccess in [true, false] {
            XCTAssertEqual(LocalScanVerdict(foundUsage: true, needsFolderAccess: needsFolderAccess), .found)
        }
        XCTAssertEqual(LocalScanVerdict(foundUsage: false, needsFolderAccess: true), .folderAccessMissing)
        XCTAssertEqual(LocalScanVerdict(foundUsage: false, needsFolderAccess: false), .empty)
    }

    /// The same words as the upload log, so one search finds both.
    func testTheUploadLogUsesTheSameWords() {
        XCTAssertEqual(LocalScanVerdict.empty.rawValue, UploadOutcome.Reason.scanEmpty.rawValue)
        XCTAssertEqual(LocalScanVerdict.folderAccessMissing.rawValue, UploadOutcome.Reason.folderAccessMissing.rawValue)
    }

    /// The app's word, as the helper reads it from the app group.
    func testTheHelperReadsTheAppsWord() throws {
        let name = "com.clipulse.tests.scan-verdict.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        XCTAssertNil(HelperIPC.loadScanVerdict(defaults), "nothing recorded")
        for verdict in LocalScanVerdict.allCases {
            HelperIPC.recordScanVerdict(verdict, to: defaults)
            XCTAssertEqual(HelperIPC.loadScanVerdict(defaults), verdict)
        }
        defaults.set("scan_something_newer", forKey: HelperIPC.scanVerdictKey)
        XCTAssertNil(HelperIPC.loadScanVerdict(defaults), "a word this build does not know is not repeated")
    }

    // MARK: - The two writers

    /// The helper target has no tests, so its loop is read. It asks each
    /// collector why it is not ready and classifies a failure as the app does.
    func testTheHelperReportsWithTheSharedCode() throws {
        let daemon = try Self.code("CLIPulseHelper/HelperDaemon.swift")
        let start = try XCTUnwrap(daemon.range(of: "func collectProviderQuotas() async -> ProviderQuotaCollection {"))
        let end = try XCTUnwrap(daemon.range(of: "func reportClaudeKeychainAccess(", range: start.upperBound..<daemon.endIndex))
        let loop = daemon[start.upperBound..<end.lowerBound]
        for part in [
            "CollectorRegistry.collectors.first { $0.kind == config.kind }",
            "CollectorRunner.preflight(config: config, collector: registered)",
            "StrictPrivacySkipLog.$current.withValue(strictPrivacySkips)",
            "CollectorRunner.classify(collectorResult)",
            "CollectorRunner.failureOutcome(error, strictPrivacySkips: strictPrivacySkips.skips)",
            "CollectorStatusReport.map(",
            "outcomes: CollectorRunner.providerOutcomeMap(runs)",
            "flatMap(HelperIPC.loadScanVerdict)",
            "writer: .helper",
        ] {
            XCTAssertTrue(loop.contains(part), "the helper's pass no longer has: \(part)")
        }
        XCTAssertFalse(loop.contains("\"_counts\""))
        XCTAssertFalse(loop.contains("\"error\""), "the helper's own word for a failure is back")
        XCTAssertFalse(loop.contains("CollectorRegistry.collector("), "this lookup cannot say why a tool is not ready")
        XCTAssertFalse(daemon.contains("recordScanVerdict"), "the helper repeats the app's word and never writes one")
    }

    func testTheAppReportsWithTheSharedCode() throws {
        let app = try Self.code("CLIPulseCore/Sources/CLIPulseCore/AppState.swift")
        XCTAssertTrue(app.contains("CollectorStatusReport.map(outcomes: outcomes, scan: scan, writer: .app)"))
        let refresh = try Self.code("CLIPulseCore/Sources/CLIPulseCore/DataRefreshManager.swift")
        XCTAssertTrue(refresh.contains("reportCollectorStatusIfNeeded(outcomes, scan: scan)"))
    }

    /// PRIVACY.md lists what this Mac's helper readings hold.
    func testPrivacyNamesWhatTheTwoKeysCarry() throws {
        let policy = try String(contentsOf: Self.repoRoot.appendingPathComponent("PRIVACY.md"), encoding: .utf8)
        for claim in [
            "whether the last scan of your session logs found usage, found none or, in the App Store build, had no folder access",
            "whether the app or its background helper sent these results",
        ] {
            XCTAssertTrue(policy.contains(claim), "PRIVACY.md no longer says \"\(claim)\"")
        }
    }

    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    /// A file of the app project, without its comment lines.
    private static func code(_ path: String) throws -> String {
        try String(contentsOf: repoRoot.appendingPathComponent("CLI Pulse Bar").appendingPathComponent(path), encoding: .utf8)
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }
}
#endif
