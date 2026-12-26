import XCTest
@testable import HelperKit

final class ClaudeOAuthInjectorTests: XCTestCase {

    private var tmpDir: URL!

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-oauth-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpDir)
    }

    private func writeCreds(_ oauth: [String: Any]) throws -> URL {
        let url = tmpDir.appendingPathComponent(".credentials.json")
        let data = try JSONSerialization.data(withJSONObject: ["claudeAiOauth": oauth])
        try data.write(to: url)
        return url
    }

    private func ms(_ date: Date) -> Int { Int(date.timeIntervalSince1970 * 1000) }

    /// Resolves with a fixed clock and an empty environment, and checks that
    /// the file and its folder are left as they were.
    private func resolve(
        _ url: URL, now: Date = Date(), environment: [String: String] = [:],
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> String? {
        let fm = FileManager.default
        let written = Date(timeIntervalSince1970: 1_700_000_000)
        try fm.setAttributes([.modificationDate: written], ofItemAtPath: url.path)
        let before = try Data(contentsOf: url)
        let token = ClaudeOAuthInjector.resolveAccessToken(fileURL: url, now: now, environment: environment)
        XCTAssertEqual(try Data(contentsOf: url), before, "the file was rewritten", file: file, line: line)
        XCTAssertEqual(try fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date, written,
                       "the file was written", file: file, line: line)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: tmpDir.path), [url.lastPathComponent],
                       file: file, line: line)
        return token
    }

    // MARK: - A token with more than an hour left, or nothing

    func test_tokenWithTimeLeft_isHandedOver() throws {
        let now = Date()
        for left in [3601, 7200] as [TimeInterval] {
            let url = try writeCreds([
                "accessToken": "valid-access",
                "refreshToken": "rt-1",
                "expiresAt": ms(now.addingTimeInterval(left)),
                "subscriptionType": "max",
            ])
            XCTAssertEqual(try resolve(url, now: now), "valid-access", "\(left) s left")
        }
    }

    func test_tokenWithAnHourOrLess_handsOverNothing() throws {
        let now = Date()
        for left in [3600, 59 * 60, 60, 0, -60, -86_400] as [TimeInterval] {
            let url = try writeCreds([
                "accessToken": "stale-access",
                "refreshToken": "rt-old",
                "expiresAt": ms(now.addingTimeInterval(left)),
            ])
            XCTAssertNil(try resolve(url, now: now), "\(left) s left")
        }
    }

    func test_tokenWithAnUnknownEnd_handsOverNothing() throws {
        XCTAssertNil(try resolve(writeCreds(["accessToken": "a", "refreshToken": "rt"])))
        XCTAssertNil(try resolve(writeCreds(["accessToken": "a", "expiresAt": NSNull()])))
        XCTAssertNil(try resolve(writeCreds(["accessToken": "a", "expiresAt": "tomorrow"])))
    }

    func test_noUsableToken_handsOverNothing() throws {
        let end = ms(Date().addingTimeInterval(7200))
        XCTAssertNil(try resolve(writeCreds(["accessToken": "", "refreshToken": "rt", "expiresAt": end])))
        XCTAssertNil(try resolve(writeCreds(["refreshToken": "rt", "expiresAt": end])))
        let url = tmpDir.appendingPathComponent(".credentials.json")
        try Data("not json".utf8).write(to: url)
        XCTAssertNil(try resolve(url))
        XCTAssertNil(ClaudeOAuthInjector.resolveAccessToken(
            fileURL: tmpDir.appendingPathComponent("does-not-exist.json"), environment: [:]))
    }

    func test_tokenTheUserSetForTheHelper_isLeftAlone() throws {
        let url = try writeCreds(["accessToken": "from-file", "expiresAt": ms(Date().addingTimeInterval(7200))])
        XCTAssertNil(try resolve(url, environment: ["CLAUDE_CODE_OAUTH_TOKEN": "the-users-own"]))
        XCTAssertEqual(try resolve(url, environment: ["CLAUDE_CODE_OAUTH_TOKEN": ""]), "from-file")
    }

    func test_fdEnvVarName_isExact() {
        // The exact name matters — CLAUDE_CODE_OAUTH_TOKEN_FD does NOT work.
        XCTAssertEqual(ClaudeOAuthInjector.fdEnvVar, "CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR")
    }

    // MARK: - Codex review hardening (2026-06-29)

    func test_epochToDate_disambiguatesMsVsSeconds() {
        let now = Date()
        let ms = now.timeIntervalSince1970 * 1000.0
        let s = now.timeIntervalSince1970
        XCTAssertEqual(ClaudeOAuthInjector.epochToDate(ms).timeIntervalSince1970, now.timeIntervalSince1970, accuracy: 1)
        XCTAssertEqual(ClaudeOAuthInjector.epochToDate(s).timeIntervalSince1970, now.timeIntervalSince1970, accuracy: 1)
        XCTAssertEqual(ClaudeOAuthInjector.epochToDate(0).timeIntervalSince1970, 0)
    }

    func test_secondsEpoch_validToken_notMisreadAsExpired() throws {
        // A future expiry expressed in SECONDS must be treated as valid (not
        // 1970).
        let url = try writeCreds([
            "accessToken": "valid-seconds",
            "refreshToken": "rt",
            "expiresAt": Int(Date().addingTimeInterval(7200).timeIntervalSince1970), // seconds
        ])
        XCTAssertEqual(try resolve(url), "valid-seconds")
    }
}
