#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 1.67: Codex's sign-in is Codex's. CLI Pulse reads the access token in
/// `auth.json` and asks for the limits with it; it does not renew the sign-in
/// and does not write the file. When the token has expired or is refused, the
/// card waits for Codex, which renews it whenever it runs.
///
/// Every sign-in here is invented and lies in a temporary `CODEX_HOME`; the
/// usage request is a stub.
final class CodexLoginReadOnlyTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        try isolateSharedCredentialOwner()
    }

    /// The access tokens the usage request was given.
    private final class Sent: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var tokens: [String] { lock.withLock { stored } }
        func note(_ token: String) { lock.withLock { stored.append(token) } }
    }

    private static let usageBody = Data("""
    {"plan_type":"plus","rate_limit":{
      "primary_window":{"used_percent":12,"limit_window_seconds":18000,"reset_at":1800003600}}}
    """.utf8)

    /// An unsigned JWT with one `exp` claim, which is all `jwtExpiry` reads.
    private static func jwt(hoursLeft: Double) -> String {
        func segment(_ object: [String: Any]) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let expiry = now.addingTimeInterval(hoursLeft * 3600)
        return "\(segment(["alg": "RS256"])).\(segment(["exp": Int(expiry.timeIntervalSince1970)])).not-verified"
    }

    /// An `auth.json` shaped like Codex's, renewal token included.
    private func signedIn(token: String) throws -> URL {
        try writeAuthFile([
            "auth_mode": "chatgpt",
            "OPENAI_API_KEY": NSNull(),
            "last_refresh": "2026-08-23T05:57:04.859771Z",
            "tokens": [
                "access_token": token, "refresh_token": "rt-invented",
                "id_token": "it-invented", "account_id": "account-invented",
            ],
        ])
    }

    private func signedInWithAPIKey() throws -> URL {
        try writeAuthFile(["auth_mode": "apikey", "OPENAI_API_KEY": "sk-invented", "tokens": NSNull()])
    }

    /// Writes `auth.json` into a `CODEX_HOME` of its own and returns the folder.
    private func writeAuthFile(_ auth: [String: Any]) throws -> URL {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipulse-codex-login-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: auth).write(to: home.appendingPathComponent("auth.json"))
        setenv("CODEX_HOME", home.path, 1)
        addTeardownBlock {
            unsetenv("CODEX_HOME")
            try? FileManager.default.removeItem(at: home)
        }
        return home
    }

    /// Runs `collect` with a usage request that answers, or fails with `status`.
    private func collect(status: Int? = nil, sent: Sent = Sent()) async throws -> CollectorResult {
        let collector = CodexCollector(
            resetCredits: nil,
            usageFetch: { token, _ in
                sent.note(token)
                if let status { throw CollectorError.httpError(status: status, provider: "Codex") }
                return try CodexCollector.parseUsage(Self.usageBody)
            },
            now: { Self.now })
        return try await collector.collect(config: ProviderConfig(kind: .codex))
    }

    private func failure(status: Int? = nil, sent: Sent = Sent()) async throws -> Error {
        do {
            _ = try await collect(status: status, sent: sent)
        } catch {
            return error
        }
        XCTFail("the read succeeded")
        throw CancellationError()
    }

    private static func outcome(_ error: Error) -> CollectorOutcome {
        CollectorRunner.failureOutcome(error, strictPrivacySkips: [])
    }

    // MARK: - What the card says

    func testAnExpiredTokenIsNotSentAndSaysCodexRenewsIt() async throws {
        for hoursLeft in [-240.0, -1, 0] {
            _ = try signedIn(token: Self.jwt(hoursLeft: hoursLeft))
            let sent = Sent()
            let error = try await failure(sent: sent)
            XCTAssertEqual(sent.tokens, [], "an expired token was sent (\(hoursLeft) h left)")
            XCTAssertEqual(Self.outcome(error), .notReady(.loginExpired))
            // The Test button.
            XCTAssertEqual(error.localizedDescription, L10n.collectorStatus.waitingForCodexHint)
        }
        // Up to 1.66 a token this close to its end was renewed. It still works.
        let token = Self.jwt(hoursLeft: 1)
        _ = try signedIn(token: token)
        let sent = Sent()
        let result = try await collect(sent: sent)
        XCTAssertEqual(sent.tokens, [token])
        XCTAssertEqual(result.usage.remaining, 88)
    }

    func testARefusedSignInWaitsForCodex() async throws {
        // An opaque token says nothing about its age: only the answer does.
        for token in [Self.jwt(hoursLeft: 24), "opaque-invented"] {
            _ = try signedIn(token: token)
            let error = try await failure(status: 401)
            XCTAssertEqual(Self.outcome(error), .notReady(.loginExpired), token)
        }
        // Nothing but a refusal of the sign-in: these are not Codex's to renew.
        for (status, category) in [(403, CollectorFailureCategory.forbidden), (429, .http), (500, .http)] {
            _ = try signedIn(token: Self.jwt(hoursLeft: 24))
            let error = try await failure(status: status)
            XCTAssertEqual(Self.outcome(error), .failed(category), "HTTP \(status)")
        }
    }

    func testARefusedAPIKeyStaysAnAuthFailure() async throws {
        _ = try signedInWithAPIKey()
        let sent = Sent()
        let error = try await failure(status: 401, sent: sent)
        XCTAssertEqual(sent.tokens, ["sk-invented"])
        XCTAssertEqual(Self.outcome(error), .failed(.auth),
                       "Codex running does not renew an API key")
    }

    // MARK: - Nothing is written

    func testAuthFileIsByteIdenticalAfterEveryPath() async throws {
        let paths: [(String, URL, Int?)] = [
            ("fresh", try signedIn(token: Self.jwt(hoursLeft: 200)), nil),
            ("about to expire", try signedIn(token: Self.jwt(hoursLeft: 1)), nil),
            ("expired", try signedIn(token: Self.jwt(hoursLeft: -1)), nil),
            ("refused", try signedIn(token: Self.jwt(hoursLeft: 24)), 401),
            ("server error", try signedIn(token: Self.jwt(hoursLeft: 24)), 500),
            ("opaque", try signedIn(token: "opaque-invented"), nil),
            ("API key", try signedInWithAPIKey(), nil),
            ("refused API key", try signedInWithAPIKey(), 401),
        ]
        for (path, home, status) in paths {
            setenv("CODEX_HOME", home.path, 1)
            let file = home.appendingPathComponent("auth.json")
            let before = try Data(contentsOf: file)
            // The date too: writing the same bytes back is still a write, and
            // can meet Codex's own.
            let written = Date(timeIntervalSince1970: 1_700_000_000)
            try FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: file.path)
            _ = try? await collect(status: status)
            XCTAssertEqual(try Data(contentsOf: file), before, "\(path): Codex's sign-in was changed")
            XCTAssertEqual(
                try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date, written,
                "\(path): Codex's file was written")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path), ["auth.json"], path)
        }
    }

    /// The test above cannot see a request that a stub does not stand for.
    func testNoSourceRenewsOrWritesCodexsLogin() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CLIPulseCore")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 100, "control: the sources were not found")
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(source.contains("auth.openai.com"), "\(file.lastPathComponent) talks to Codex's sign-in server")
        }
        let collector = try String(
            contentsOf: sources.appendingPathComponent("Collectors/CodexCollector.swift"), encoding: .utf8)
        for text in ["refresh_token", ".write(", "createFile", "removeItem", "FileHandle"] {
            XCTAssertFalse(collector.contains(text), "the Codex collector has `\(text)`")
        }
    }
}
#endif
