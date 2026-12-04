#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 1.65: Cursor says "Authentication failed" only when Cursor rejected a
/// cookie that was sent. Until 1.64 it said so whenever there was none: on
/// every App Store Mac, where the sandbox hides every browser's cookies, and
/// on every direct download whose browsers held no Cursor session.
final class CursorReadinessTests: XCTestCase {

    /// Counts what would have opened the browsers' cookie stores.
    private final class Resolver: @unchecked Sendable {
        private(set) var asked: [CookieSource?] = []
        let answer: CookieResolutionResult
        init(_ answer: CookieResolutionResult = .unavailable) { self.answer = answer }
        func resolve(_ config: ProviderConfig) -> CookieResolutionResult {
            asked.append(config.cookieSource)
            return answer
        }
    }

    private func cursor(sandboxed: Bool, _ resolver: Resolver) -> CursorCollector {
        CursorCollector(isSandboxed: sandboxed) { resolver.resolve($0) }
    }

    private func outcome(_ collector: CursorCollector, _ config: ProviderConfig) async -> CollectorOutcome? {
        await CollectorRunner.run(
            configs: [config], maxConcurrent: 1, collectorResolver: { _ in collector },
            execute: { config, collector in
                do { return .success(try await collector.collect(config: config)) } catch { return .failure(error) }
            }
        ).first?.outcome
    }

    /// The App Store build: no browser is opened and nothing is sent, whatever
    /// source is saved. What is missing is the pasted cookie.
    func testTheAppStoreBuildAsksForACookieAndOpensNoBrowser() async {
        for source: CookieSource? in [nil, .automatic, .manual, .safari, .chrome, .firefox] {
            let resolver = Resolver()
            let collector = cursor(sandboxed: true, resolver)
            let config = ProviderConfig(kind: .cursor, cookieSource: source)
            XCTAssertEqual(collector.readiness(config: config), .notReady(.needsCookie), "\(String(describing: source))")
            let result = await outcome(collector, config)
            XCTAssertEqual(result, .notReady(.needsCookie))
            XCTAssertEqual(resolver.asked.count, 0, "\(String(describing: source)): a browser was asked")
        }
    }

    /// A pasted cookie makes it ready in both builds, whatever the source.
    func testAPastedCookieMakesItReady() {
        for sandboxed in [true, false] {
            for source: CookieSource? in [nil, .automatic, .manual, .safari] {
                let config = ProviderConfig(kind: .cursor, cookieSource: source, manualCookieHeader: "session=x")
                XCTAssertEqual(cursor(sandboxed: sandboxed, Resolver()).readiness(config: config), .ready)
            }
        }
    }

    /// The direct download looks in the browsers by default, and when they
    /// hold no session it says that.
    func testTheDirectDownloadSaysWhenNoBrowserHoldsASession() async {
        for source: CookieSource? in [nil, .automatic] {
            let resolver = Resolver()
            let result = await outcome(cursor(sandboxed: false, resolver), ProviderConfig(kind: .cursor, cookieSource: source))
            XCTAssertEqual(result, .notReady(.noBrowserSession))
            XCTAssertEqual(resolver.asked, [.automatic])
        }
        // A source that imports nothing needs a pasted cookie. "Sign in to
        // Cursor in its own app" could not help.
        for source: CookieSource in [.manual, .safari, .chrome, .firefox] {
            let resolver = Resolver()
            let result = await outcome(cursor(sandboxed: false, resolver), ProviderConfig(kind: .cursor, cookieSource: source))
            XCTAssertEqual(result, .notReady(.needsCookie))
            XCTAssertEqual(resolver.asked.count, 0)
        }
    }

    /// The word keeps its meaning: sent, and rejected.
    func testARejectedCookieIsStillAnAuthenticationFailure() {
        let signedOut = CollectorError.notSignedIn(CredentialProblem("Cursor", .notSignedInOpenOrPaste("cursor.com")))
        XCTAssertEqual(CollectorRunner.failureOutcome(signedOut, strictPrivacySkips: []), .failed(.auth))
        XCTAssertEqual(
            CollectorRunner.failureOutcome(CollectorError.httpError(status: 401, provider: "Cursor"), strictPrivacySkips: []),
            .failed(.auth))
    }

    /// The editor's Test button shows the failure's own sentence, and the log
    /// keeps what the run ended with.
    func testTheTestButtonShowsTheRowsHint() async {
        do {
            _ = try await cursor(sandboxed: false, Resolver()).collect(config: ProviderConfig(kind: .cursor))
            XCTFail("no cookie, and it went on")
        } catch {
            XCTAssertEqual(error.localizedDescription, L10n.collectorStatus.noBrowserSessionHint("Cursor"))
            XCTAssertTrue(CollectorError.logText(for: error).contains("no_session"), CollectorError.logText(for: error))
        }
    }
}
#endif
