import XCTest
@testable import CLIPulseCore

#if os(macOS)

/// v1.50 W-A. An unauthenticated Mac in "local mode" must not talk to the
/// network before its owner has been shown anything.
///
/// The test below pins the decision, not the plumbing: revert `requireUserID()`
/// to `userId ?? ""` and the silence test fails, because the stub counts a
/// request that should never have been made.
///
/// The other half of W-A, the Codex sign-in that was renewed on every pass, is
/// gone since 1.67: nothing here renews it (`CodexLoginReadOnlyTests`).
final class LocalModeOutboundSilenceTests: XCTestCase {

    // MARK: - No user id, no request

    /// `refreshLocal` finishes by calling `completeRefresh()`, which starts
    /// `refreshYieldScore()`, which calls `settings()`. On an unauthenticated
    /// Mac that used to become `GET /rest/v1/user_settings?user_id=eq.&select=*`
    /// on every refresh tick. Production edge logs for 2026-08-24 show a real
    /// 1.49.0 install doing exactly that, roughly every two minutes, answered
    /// 400 each time.
    ///
    /// The assertion that matters is `requestCount == 0`. Throwing is the
    /// mechanism; not reaching the wire is the requirement.
    func testUserScopedCallWithNoSessionMakesNoRequest() async {
        CountingStubProtocol.reset()
        let api = APIClient(
            supabaseURL: "https://stub.cli-pulse.test",
            supabaseAnonKey: "anon",
            session: CountingStubProtocol.makeSession()
        )

        do {
            _ = try await api.settings()
            XCTFail("settings() must not succeed without a signed-in user")
        } catch let error as APIError {
            XCTAssertEqual(error, .notAuthenticated)
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        XCTAssertEqual(
            CountingStubProtocol.requestCount, 0,
            "an unauthenticated user-scoped call must not reach the network at all"
        )
    }

    /// Same guard, exercised through the other user-scoped readers, so a future
    /// change that re-opens one of them is caught. `alerts`, `devices` and
    /// `sessions` all run on the authenticated refresh path; `settings` is the
    /// one the local-mode path reaches, and it is covered above.
    func testEveryUserScopedReaderStaysSilentWithoutASession() async {
        CountingStubProtocol.reset()
        let api = APIClient(
            supabaseURL: "https://stub.cli-pulse.test",
            supabaseAnonKey: "anon",
            session: CountingStubProtocol.makeSession()
        )

        for call in [
            ("alerts", { try await api.alerts() as Any }),
            ("devices", { try await api.devices() as Any }),
            ("sessions", { try await api.sessions() as Any }),
        ] as [(String, () async throws -> Any)] {
            do {
                _ = try await call.1()
                XCTFail("\(call.0)() must not succeed without a signed-in user")
            } catch let error as APIError {
                XCTAssertEqual(error, .notAuthenticated, "\(call.0)")
            } catch {
                XCTFail("\(call.0): unexpected error \(error)")
            }
        }

        XCTAssertEqual(CountingStubProtocol.requestCount, 0)
    }

    /// A `.notAuthenticated` raised locally says nothing about whether the
    /// stored credentials are good, so it must never be a reason to delete them.
    /// `.tokenExpired` and a 401 still are.
    func testNotAuthenticatedNeverDeletesPersistedCredentials() {
        XCTAssertFalse(
            WatchSessionRestoreCredentialPolicy
                .shouldDeletePersistedCredentials(after: .notAuthenticated)
        )
        XCTAssertTrue(
            WatchSessionRestoreCredentialPolicy
                .shouldDeletePersistedCredentials(after: .tokenExpired)
        )
    }

    // MARK: - Codex's access token

    func testMalformedJWTHasNoExpiry() {
        let expiry = Date(timeIntervalSince1970: 1_787_000_000)
        XCTAssertEqual(CodexCollector.jwtExpiry(Self.jwt(expiringAt: expiry)), expiry, "control")
        for token in ["a.b", "a.b.c", "..", "a.!!!.c", ""] {
            XCTAssertNil(
                CodexCollector.jwtExpiry(token),
                "\(token) is not a readable JWT"
            )
        }
    }

    // MARK: - Helpers

    /// An unsigned JWT carrying one `exp` claim. `jwtExpiry` never verifies the
    /// signature, so a placeholder is the honest fixture here.
    private static func jwt(expiringAt date: Date) -> String {
        func segment(_ object: [String: Any]) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let header = segment(["alg": "RS256", "typ": "JWT"])
        let payload = segment(["exp": Int(date.timeIntervalSince1970), "sub": "test"])
        return "\(header).\(payload).signature-not-verified"
    }
}

/// Counts every request that reaches the transport and answers 200 with an empty
/// JSON array. A test that expects silence asserts on the count; answering
/// successfully means a leak shows up as "0 expected, 1 recorded" rather than as
/// a decoding error somewhere else.
final class CountingStubProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var count = 0

    static var requestCount: Int {
        lock.lock(); defer { lock.unlock() }
        return count
    }

    static func reset() {
        lock.lock(); defer { lock.unlock() }
        count = 0
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CountingStubProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        lock.lock(); count += 1; lock.unlock()
        return true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard
            let url = request.url,
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )
        else {
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("[]".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

#endif
