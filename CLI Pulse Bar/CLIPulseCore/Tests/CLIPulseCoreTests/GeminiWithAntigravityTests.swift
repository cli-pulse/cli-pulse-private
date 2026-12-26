#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 1.67: Antigravity's sign-in is Antigravity's, and CLI Pulse does not use it.
/// Where Antigravity is used and nothing else gives Gemini limits, the card says
/// that Antigravity's are not shown; a Gemini CLI login that works still gives
/// its own, and one that should work and does not still says what is wrong.
/// What the Developer ID app reads on a click: `AntigravityUsageReaderTests`.
///
/// Every sign-in here is invented, and no test reads this Mac's keychain, its
/// home folder or the network.
final class GeminiWithAntigravityTests: XCTestCase {

    override func setUpWithError() throws {
        try super.setUpWithError()
        try isolateSharedCredentialOwner()
    }

    // MARK: - The collector

    private typealias Google = @Sendable (_ path: String) throws -> (status: Int, body: Data)

    private static let limits = Data(#"{"buckets":[{"modelId":"gemini-3-pro","remainingFraction":0.4}]}"#.utf8)

    /// A Google that serves a paid account's limits.
    private static let serving: Google = { path in
        path.hasSuffix("loadCodeAssist")
            ? (200, Data(#"{"currentTier":{"id":"standard-tier"}}"#.utf8))
            : (200, limits)
    }

    private static let live = Data(
        #"{"access_token":"invented-token","refresh_token":"invented","expiry_date":4102444800000}"#.utf8)

    /// - Parameter login: whether `oauth_creds.json` holds a live sign-in.
    private func collector(
        login: Bool, antigravity: Bool = true, google: @escaping Google = serving
    ) -> GeminiCollector {
        collector(file: login ? Self.live : nil, antigravity: antigravity, google: google)
    }

    /// - Parameter file: what `oauth_creds.json` holds.
    private func collector(
        file: Data?, antigravity: Bool = true, google: @escaping Google = serving
    ) -> GeminiCollector {
        GeminiCollector(environment: .init(
            ownTokens: { _, _ in nil },
            read: { $0.hasSuffix("/.gemini/oauth_creds.json") ? file : nil },
            antigravityIsUsed: { antigravity },
            load: { request in
                let url = try XCTUnwrap(request.url)
                let answer = try google(url.path)
                return (answer.body, try XCTUnwrap(HTTPURLResponse(
                    url: url, statusCode: answer.status, httpVersion: nil, headerFields: nil)))
            }))
    }

    /// The entry that has this Mac's login.
    private let mine = ProviderConfig(kind: .gemini, accountID: UUID())

    /// What the refresh makes of one Gemini entry, `isAvailable` first.
    private func outcome(_ collector: GeminiCollector, _ entry: ProviderConfig? = nil) async -> CollectorOutcome {
        let config = entry ?? mine
        guard collector.isAvailable(config: config) else {
            guard case .notReady(let reason) = collector.readiness(config: config) else { return .ranButEmpty }
            return .notReady(reason)
        }
        do {
            _ = try await collector.collect(config: config)
            return .producedData
        } catch {
            return CollectorRunner.failureOutcome(error, strictPrivacySkips: [])
        }
    }

    func testAntigravityWithoutAGeminiLoginSaysItsLimitsAreNotShown() async {
        let without = await outcome(collector(login: false))
        XCTAssertEqual(without, .notReady(.antigravityNotShown))
        // Without Antigravity, a missing login is what it was.
        XCTAssertFalse(collector(login: false, antigravity: false).isAvailable(config: mine))
    }

    /// Google's answer to a personal account's Gemini CLI login: with
    /// Antigravity here, where the account's limits are is what helps.
    func testAPersonalAccountsEndedGeminiCLISaysItToo() async {
        let ended: Google = { path in
            path.hasSuffix("loadCodeAssist")
                ? (200, GeminiAPITestHelpers.loadCodeAssistUnsupportedClientResponse())
                : (403, GeminiAPITestHelpers.quotaSubscriptionRequiredResponse())
        }
        let used = await outcome(collector(login: true, google: ended))
        XCTAssertEqual(used, .notReady(.antigravityNotShown))
        let notUsed = await outcome(collector(login: true, antigravity: false, google: ended))
        XCTAssertEqual(notUsed, .failed(.retired))
    }

    func testAWorkingGeminiCLILoginStillWins() async throws {
        let result = try await collector(login: true).collect(config: mine)
        XCTAssertEqual(result.usage.remaining, 40)
        XCTAssertEqual(result.usage.tiers.map(\.name), ["Pro"])
    }

    /// The login is there and should work: what went wrong stays on the card.
    func testAServerErrorOfTheGeminiLoginIsNotHidden() async {
        for (status, category) in [(503, CollectorFailureCategory.http), (429, .http), (401, .auth)] {
            let shown = await outcome(collector(login: true, google: { _ in (status, Data("{}".utf8)) }))
            XCTAssertEqual(shown, .failed(category), "HTTP \(status)")
        }
    }

    func testANetworkFailureOfTheGeminiLoginIsNotHidden() async {
        for code in [URLError.Code.notConnectedToInternet, .timedOut] {
            let shown = await outcome(collector(login: true, google: { _ in throw URLError(code) }))
            XCTAssertEqual(shown, .failed(.network), "\(code)")
        }
    }

    // MARK: - A login that has to be renewed first

    /// `oauth_creds.json` with an expired token. `hd`: the company or school of
    /// a Workspace account; a personal one has none. The refresh token is new
    /// each time, because a renewed token is kept for as long as the tests run.
    private func expired(hd: String?, canBeRenewed: Bool = true) -> Data {
        var file: [String: Any] = [
            "access_token": "expired-token", "expiry_date": 1000,
            "id_token": GeminiAPITestHelpers.makeIDToken(email: "someone@example.com", hostedDomain: hd),
        ]
        if canBeRenewed { file["refresh_token"] = "invented-\(UUID().uuidString)" }
        return GeminiAPITestHelpers.jsonData(file)
    }

    /// Google's answer to every renewal; the limits would be served.
    private func renewal(_ status: Int) -> Google {
        { path in try path == "/token" ? (status, Data(#"{"error":"invented"}"#.utf8)) : Self.serving(path) }
    }

    /// Somebody who moved from the Gemini CLI to Antigravity still has the old
    /// login file, and Google renews it no more. "Sign in again" cannot work.
    func testAPersonalLoginThatGoogleRenewsNoMoreSaysItToo() async {
        for file in [expired(hd: nil), expired(hd: nil, canBeRenewed: false)] {
            for status in [400, 401] {
                // Every refresh, not only the first.
                let gemini = collector(file: file, google: renewal(status))
                for _ in 0..<2 {
                    let used = await outcome(gemini)
                    XCTAssertEqual(used, .notReady(.antigravityNotShown), "HTTP \(status)")
                }
                let notUsed = await outcome(collector(file: file, antigravity: false, google: renewal(status)))
                XCTAssertEqual(notUsed, .failed(.retired), "HTTP \(status)")
            }
        }
    }

    /// A Workspace account's login should work: signing in again is the fix.
    func testAWorkspaceLoginThatGoogleRenewsNoMoreAsksToSignIn() async {
        do {
            _ = try await collector(file: expired(hd: "example.com"), google: renewal(400)).collect(config: mine)
            XCTFail("there is no live token")
        } catch CollectorError.missingCredentials(let problem) {
            XCTAssertEqual(problem.issue, .sessionExpiredSignInAgain)
        } catch {
            XCTFail("\(error)")
        }
        let nothingToRenewWith = await outcome(
            collector(file: expired(hd: "example.com", canBeRenewed: false), google: renewal(400)))
        XCTAssertEqual(nothingToRenewWith, .failed(.auth))
    }

    /// Google not reached, or with another answer than a token or a no to the
    /// login (400, 401), while the token is renewed: every refresh throws what it
    /// was, for a personal account too, and none calls the login expired.
    func testARenewalThatFailsOtherwiseIsNotAnExpiredLogin() async {
        var failures: [(google: Google, shown: Error)] = [302, 403, 404, 408, 429, 500, 503].map { status in
            (renewal(status), CollectorError.httpError(status: status, provider: "Gemini"))
        }
        failures.append((renewal(200), CollectorError.parseFailed("Gemini token renewal: no access token")))
        let unanswered: [Error] = [
            URLError(.notConnectedToInternet), URLError(.timedOut), URLError(.cancelled), CancellationError(),
        ]
        failures += unanswered.map { error in ({ _ in throw error }, error) }

        for hd in ["example.com", nil] {
            for (google, shown) in failures {
                do {
                    _ = try await collector(file: expired(hd: hd), google: google).collect(config: mine)
                    XCTFail("there is no live token")
                } catch {
                    XCTAssertEqual(CollectorError.logText(for: error), CollectorError.logText(for: shown))
                }
            }
        }
        // None of that has silenced what a later refresh finds out.
        do {
            _ = try await collector(file: expired(hd: "example.com"), google: renewal(400)).collect(config: mine)
            XCTFail("there is no live token")
        } catch CollectorError.missingCredentials(let problem) {
            XCTAssertEqual(problem.issue, .sessionExpiredSignInAgain)
        } catch {
            XCTFail("\(error)")
        }
    }

    /// The same for CLI Pulse's own sign-in, whose renewal has its own errors.
    func testWhichRenewalErrorsSayNothingAboutTheLogin() {
        func category(_ error: Error) -> CollectorFailureCategory? {
            GeminiCollector.otherRenewalFailure(error).map(CollectorFailureCategory.categorize)
        }
        XCTAssertEqual(category(GeminiOAuthError.tokenRefreshFailed(503)), .http)
        XCTAssertEqual(category(GeminiOAuthError.tokenRefreshFailed(429)), .http)
        XCTAssertEqual(category(GeminiOAuthError.tokenRefreshFailed(403)), .forbidden)
        XCTAssertEqual(category(GeminiOAuthError.tokenRefreshFailed(404)), .http)
        XCTAssertEqual(category(GeminiOAuthError.invalidTokenResponse), .parse)
        XCTAssertEqual(category(GeminiOAuthError.credentialPersistenceFailed), .other)
        XCTAssertEqual(category(URLError(.timedOut)), .network)
        // Not tried while a keychain dialog is up.
        let notTried = CollectorError.silentBackoff(CredentialProblem("Gemini", .tokenExpiredSilenced("15")))
        XCTAssertEqual((GeminiCollector.otherRenewalFailure(notTried) as? CollectorError)?.isSilent, true)
        for refused in [
            GeminiOAuthError.tokenRefreshFailed(400), GeminiOAuthError.tokenRefreshFailed(401),
            GeminiOAuthError.noRefreshToken, CollectorError.httpError(status: 400, provider: "Gemini"),
        ] as [Error] {
            XCTAssertNil(category(refused), "\(refused)")
        }
    }

    /// Antigravity's limits belong to this Mac's login, and one entry has that:
    /// the other keeps its own reason.
    func testAnEntryWithoutThisMacsLoginDoesNotSpeakForAntigravity() async {
        let holder = await outcome(collector(login: false))
        let other = await outcome(collector(login: false), ProviderConfig(kind: .gemini, accountID: UUID()))
        XCTAssertEqual(holder, .notReady(.antigravityNotShown))
        XCTAssertEqual(other, .notReady(.sharedCredentialTaken))

        // Disconnected in Settings: it may not have this Mac's login at all.
        var disconnected = ProviderConfig(kind: .gemini, accountID: mine.accountID)
        disconnected.sharedCredentialFallbackDisabled = true
        XCTAssertFalse(collector(login: false).isAvailable(config: disconnected))
    }

    // MARK: - What it says

    func testTheReasonIsAFactInEveryLanguage() throws {
        let previous = LocaleOverrideStore.shared.override
        defer { LocaleOverrideStore.shared.set(previous) }
        LocaleOverrideStore.shared.set("en")
        let english = [L10n.collectorStatus.antigravity, L10n.collectorStatus.antigravityNotShownHint]
        for localization in LocaleOverrideStore.shippedLocalizations {
            LocaleOverrideStore.shared.set(localization)
            let shown = CollectorOutcomePresentation.of(.notReady(.antigravityNotShown), providerName: "Gemini")
            let hint = try XCTUnwrap(shown.nextStep)
            XCTAssertEqual(shown.severity, .normal, "nothing here is to be fixed")
            XCTAssertTrue(shown.label.contains("Antigravity"), "\(localization): \(shown.label)")
            XCTAssertTrue(hint.contains("agy usage"), "\(localization): the command is not named: \(hint)")
            if localization != "en" {
                XCTAssertNotEqual([shown.label, hint], english, "\(localization) shows the English text")
            }
        }
    }

    /// Gemini has no figures of its own then: only its card says why.
    func testTheCardIsKeptWithoutFigures() {
        XCTAssertTrue(CollectorOutcome.notReady(.antigravityNotShown).keepsTheCard)
    }

    /// One Gemini account that works: its limits are the news, not the other's.
    func testAWorkingSiblingIsNotHidden() {
        let antigravity = CollectorRun(kind: .gemini, outcome: .notReady(.antigravityNotShown))
        for outcome in [CollectorOutcome.producedData, .ranButEmpty, .failed(.network), .notReady(.missingCredentials)] {
            let other = CollectorRun(kind: .gemini, outcome: outcome)
            for runs in [[antigravity, other], [other, antigravity]] {
                XCTAssertEqual(CollectorRunner.providerOutcomeMap(runs)[.gemini], outcome)
            }
        }
        // Beside an entry without this Mac's login it is what there is to say.
        let taken = CollectorRun(kind: .gemini, outcome: .notReady(.sharedCredentialTaken))
        for runs in [[antigravity, taken], [taken, antigravity]] {
            XCTAssertEqual(CollectorRunner.providerOutcomeMap(runs)[.gemini], .notReady(.antigravityNotShown))
        }
    }

    /// "Needs reconnect" would send the user to sign in to a Gemini CLI that
    /// Google has ended for them.
    func testTheAccountsRowDoesNotAskToReconnect() {
        func status(_ outcome: CollectorOutcome?, _ kind: ProviderKind = .gemini, connected: Bool = false)
            -> ProviderAccountRowStatus {
            .of(kind, isConnected: connected, loginIsTaken: false, outcome: outcome)
        }
        XCTAssertEqual(status(.notReady(.antigravityNotShown)), .antigravityNotShown)
        XCTAssertEqual(status(.notReady(.antigravityNotShown), connected: true), .connected)
        XCTAssertEqual(status(.notReady(.missingCredentials)), .needsReconnect)
        XCTAssertEqual(status(.failed(.network)), .needsReconnect)
        XCTAssertEqual(ProviderAccountRowStatus.antigravityNotShown.label, L10n.collectorStatus.antigravity)
        XCTAssertEqual(ProviderAccountRowStatus.antigravityNotShown.hint, L10n.collectorStatus.antigravityNotShownHint)
    }

    // MARK: - Antigravity's sign-in

    /// Its token file, the endpoint 1.66 asked with it and its client secret.
    func testNoSourceUsesAntigravitysLogin() throws {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var seen = 0
        for root in ["Sources/CLIPulseCore", "../CLI Pulse Bar", "../CLIPulseHelper", "../../HelperSwift/Sources"] {
            let files = try XCTUnwrap(FileManager.default.enumerator(
                at: package.appendingPathComponent(root), includingPropertiesForKeys: nil))
            for case let url as URL in files where url.pathExtension == "swift" {
                seen += 1
                let text = try String(contentsOf: url, encoding: .utf8)
                for name in ["antigravity-oauth-token", "daily-cloudcode-pa", "retrieveUserQuotaSummary", "agSecret"] {
                    XCTAssertFalse(text.contains(name), "\(url.lastPathComponent) names \(name)")
                }
            }
        }
        XCTAssertGreaterThan(seen, 300, "the sources were not found")
    }
}
#endif
