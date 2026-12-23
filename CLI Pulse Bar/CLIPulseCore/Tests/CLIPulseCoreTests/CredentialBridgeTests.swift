#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// Tests the `CredentialBridge` decode + 5-minute staleness gate — the cache that
/// feeds bridged OAuth tokens to the sandboxed helper/collectors. A wrong gate
/// silently serves stale tokens (auth fails) or drops fresh ones. Exercised via
/// the pure `decodeBridgedCredentials(_:provider:now:maxAge:)` seam (no Keychain).
final class CredentialBridgeTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private let claudeCreds: [String: Any] = ["Claude": ["accessToken": "tok-x", "rateLimitTier": "Max 20x"]]

    private func blob(ageSeconds: TimeInterval?, creds: [String: Any]) -> Data {
        var obj: [String: Any] = ["credentials": creds]
        if let age = ageSeconds {
            obj["timestamp"] = sharedISO8601Formatter.string(from: now.addingTimeInterval(-age))
        }
        return try! JSONSerialization.data(withJSONObject: obj)
    }

    func test_fresh_returns_provider_creds() {
        let out = CredentialBridge.decodeBridgedCredentials(blob(ageSeconds: 100, creds: claudeCreds),
                                                            provider: "Claude", now: now)
        XCTAssertEqual(out?["accessToken"] as? String, "tok-x")
        XCTAssertEqual(out?["rateLimitTier"] as? String, "Max 20x")
    }

    func test_stale_beyond_maxAge_returns_nil() {
        XCTAssertNil(CredentialBridge.decodeBridgedCredentials(blob(ageSeconds: 301, creds: claudeCreds),
                                                               provider: "Claude", now: now))
    }

    func test_exactly_at_maxAge_is_still_fresh() {
        // The gate is `> maxAge`, so exactly 300s old is NOT stale; 301s is.
        XCTAssertNotNil(CredentialBridge.decodeBridgedCredentials(blob(ageSeconds: 300, creds: claudeCreds),
                                                                  provider: "Claude", now: now))
        XCTAssertNil(CredentialBridge.decodeBridgedCredentials(blob(ageSeconds: 301, creds: claudeCreds),
                                                               provider: "Claude", now: now))
    }

    func test_missing_timestamp_treated_as_fresh() {
        XCTAssertNotNil(CredentialBridge.decodeBridgedCredentials(blob(ageSeconds: nil, creds: claudeCreds),
                                                                  provider: "Claude", now: now))
    }

    func test_malformed_json_returns_nil() {
        XCTAssertNil(CredentialBridge.decodeBridgedCredentials(Data("not json".utf8), provider: "Claude", now: now))
    }

    func test_absent_provider_returns_nil() {
        XCTAssertNil(CredentialBridge.decodeBridgedCredentials(blob(ageSeconds: 10, creds: claudeCreds),
                                                               provider: "Codex", now: now))
    }

    func test_custom_maxAge_is_respected() {
        let d = blob(ageSeconds: 50, creds: claudeCreds)
        XCTAssertNil(CredentialBridge.decodeBridgedCredentials(d, provider: "Claude", now: now, maxAge: 30))
        XCTAssertNotNil(CredentialBridge.decodeBridgedCredentials(d, provider: "Claude", now: now, maxAge: 60))
    }

    // MARK: - What is copied (1.67)

    func testTheBridgeCopiesOnlyWhatCodexNeeds() throws {
        func auth(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
        let signedIn = try auth([
            "auth_mode": "chatgpt",
            "last_refresh": "2026-08-23T05:57:04.859771Z",
            "tokens": [
                "access_token": "at-invented", "refresh_token": "rt-invented",
                "id_token": "it-invented", "account_id": "account-invented",
            ],
        ])
        XCTAssertEqual(CredentialBridge.bridgedCredentials(codexAuth: signedIn),
                       ["access_token": "at-invented", "account_id": "account-invented"])

        // Without a sign-in there is nothing to copy, and the old copy goes.
        for data in [
            nil, Data("not json".utf8), try auth([:]),
            try auth(["tokens": ["access_token": "", "refresh_token": "rt-invented"]]),
            try auth(["OPENAI_API_KEY": "sk-invented", "tokens": NSNull()]),
        ] {
            XCTAssertNil(CredentialBridge.bridgedCredentials(codexAuth: data))
        }
    }

    /// No other tool's sign-in is copied, and the copy that 1.66 made, with
    /// the renewal tokens in it, goes before the first refresh.
    func testNoOtherSignInIsCopiedAndTheOldCopyGoes() throws {
        let project = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let bridge = try String(
            contentsOf: project.appendingPathComponent("CLIPulseCore/Sources/CLIPulseCore/CredentialBridge.swift"),
            encoding: .utf8)
        XCTAssertTrue(bridge.contains("~/.codex/auth.json"), "control: the source was not read")
        for text in ["oauth_creds", ".credentials.json", "kilo/", "\"refresh_token\"", "refreshToken"] {
            XCTAssertFalse(bridge.contains(text), "the copy has `\(text)` again")
        }
        let app = try String(
            contentsOf: project.appendingPathComponent("CLI Pulse Bar/CLIPulseBarApp.swift"), encoding: .utf8)
        let clear = try XCTUnwrap(app.range(of: "CredentialBridge.clear()"), "the old copy stays")
        let state = try XCTUnwrap(app.range(of: "AppState(runtimeEnvironment: runtimeEnvironment)"))
        XCTAssertLessThan(clear.lowerBound, state.lowerBound, "removed after the first refresh wrote the new one")
    }
}
#endif
