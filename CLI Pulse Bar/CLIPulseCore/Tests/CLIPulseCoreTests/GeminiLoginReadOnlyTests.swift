#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 1.67: the Gemini CLI's sign-in is the Gemini CLI's. CLI Pulse reads
/// `~/.gemini/oauth_creds.json`, renews an expired token with Google and keeps
/// the new one in memory; it writes nothing under `~/.gemini`.
///
/// Every sign-in here is invented, and no test reads this Mac's keychain, its
/// home folder or the network.
final class GeminiLoginReadOnlyTests: XCTestCase {

    /// The requests a stubbed Google was sent.
    private final class Google: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [URLRequest] = []
        var requests: [URLRequest] { lock.withLock { seen } }
        var renewals: Int { requests.filter { $0.url?.host == "oauth2.googleapis.com" }.count }
        /// The tokens the limits were asked for with.
        var tokens: [String?] {
            requests.filter { $0.url?.path == "/v1internal:retrieveUserQuota" }
                .map { $0.value(forHTTPHeaderField: "Authorization") }
        }

        func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
            lock.withLock { seen.append(request) }
            let url = try XCTUnwrap(request.url)
            let body: String
            switch url.path {
            case "/token": body = #"{"access_token":"renewed-token","expires_in":3600}"#
            case "/v1internal:loadCodeAssist": body = #"{"currentTier":{"id":"standard-tier"}}"#
            case "/v1internal:retrieveUserQuota":
                body = #"{"buckets":[{"modelId":"gemini-3-pro","remainingFraction":0.4}]}"#
            default: throw URLError(.badURL)
            }
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(body.utf8), response)
        }
    }

    /// A collector whose `oauth_creds.json` holds `login`, and nothing else.
    private func collector(login: String, google: Google) -> GeminiCollector {
        GeminiCollector(onAntigravityQuota: nil, environment: .init(
            ownTokens: { _, _ in nil },
            claimLogin: { _ in true },
            read: { $0.hasSuffix("/.gemini/oauth_creds.json") ? Data(login.utf8) : nil },
            antigravityIsUsed: { false },
            load: { try google.answer($0) }))
    }

    private func login(refreshToken: String) -> String {
        #"{"access_token":"expired-token","refresh_token":"\#(refreshToken)","expiry_date":1000}"#
    }

    /// The file still has the old token at the second read: nobody wrote it.
    func testARenewedTokenIsKeptInMemory() async throws {
        let google = Google()
        let login = login(refreshToken: "invented-\(UUID().uuidString)")
        let config = ProviderConfig(kind: .gemini, accountID: UUID())
        for _ in 0..<2 {
            let result = try await collector(login: login, google: google).collect(config: config)
            XCTAssertEqual(result.usage.remaining, 40)
        }
        XCTAssertEqual(google.renewals, 1, "the renewed token was not kept: every refresh would renew it again")
        XCTAssertEqual(google.tokens, ["Bearer renewed-token", "Bearer renewed-token"])
    }

    /// Another login in the file: the token kept for the old one is not used.
    func testTheTokenKeptForAnotherLoginIsNotUsed() async throws {
        let google = Google()
        let config = ProviderConfig(kind: .gemini, accountID: UUID())
        for _ in 0..<2 {
            let login = login(refreshToken: "invented-\(UUID().uuidString)")
            _ = try await collector(login: login, google: google).collect(config: config)
        }
        XCTAssertEqual(google.renewals, 2)
    }

    /// No source file that names the folder has a call that could write there.
    func testNoSourceWritesUnderDotGemini() throws {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folder = try NSRegularExpression(pattern: #"\.gemini(?:/|")|oauth_creds"#)
        let writes = try NSRegularExpression(
            pattern: #"\.write\(|SandboxFileAccess\.write|createFile\(|replaceItem|moveItem|copyItem|removeItem|forWriting|forUpdating|O_WRONLY|O_RDWR"#)
        func hits(_ regex: NSRegularExpression, _ text: String) -> Bool {
            regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
        }

        var naming: [String] = []
        for root in ["Sources/CLIPulseCore", "../CLI Pulse Bar", "../CLIPulseHelper"] {
            let files = try XCTUnwrap(FileManager.default.enumerator(
                at: package.appendingPathComponent(root), includingPropertiesForKeys: nil))
            for case let url as URL in files where url.pathExtension == "swift" {
                let code = try String(contentsOf: url, encoding: .utf8)
                    .components(separatedBy: "\n")
                    .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                    .joined(separator: "\n")
                guard hits(folder, code) else { continue }
                naming.append(url.lastPathComponent)
                XCTAssertFalse(hits(writes, code), "\(url.lastPathComponent) names ~/.gemini and writes a file")
            }
        }
        // The check sees the two that read the login.
        XCTAssertTrue(naming.contains("GeminiCollector.swift"), "\(naming)")
        XCTAssertTrue(naming.contains("GeminiStatusProbe.swift"), "\(naming)")
    }
}
#endif
