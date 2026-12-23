#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 1.65: Gemini says why it is not ready. Until 1.64 every case but a login
/// held by another entry read "Not set up".
final class GeminiNotReadyReasonTests: XCTestCase {

    private func reason(
        disconnected: Bool = false, ownTokensNotLookedAt: Bool = false,
        folder: CollectorReadiness, loginFileFound: Bool = false
    ) -> CollectorNotReadyReason {
        GeminiCollector.notReadyReason(
            disconnected: disconnected, ownTokensNotLookedAt: ownTokensNotLookedAt,
            folder: { folder }, loginFileFound: { loginFileFound })
    }

    func testTheFoldersAnswerIsGeminis() {
        XCTAssertEqual(reason(folder: .notReady(.notInstalled)), .notInstalled)
        XCTAssertEqual(reason(folder: .notReady(.missingCredentials)), .missingCredentials)
        XCTAssertEqual(reason(folder: .notReady(.folderAccess)), .folderAccess)
        XCTAssertEqual(reason(folder: .notReady(.unknown)), .unknown)
    }

    /// A login file with a token in it: "Not signed in" would be false.
    func testALoginFileThatHoldsATokenIsNotSignedOut() {
        XCTAssertEqual(reason(folder: .notReady(.missingCredentials), loginFileFound: true), .unknown)
        // Only that answer is corrected. The file is not looked for otherwise.
        XCTAssertEqual(
            GeminiCollector.notReadyReason(
                disconnected: false, ownTokensNotLookedAt: false, folder: { .notReady(.folderAccess) },
                loginFileFound: { XCTFail("looked for a login file in a folder it may not read"); return true }),
            .folderAccess)
    }

    /// Disconnected in the provider editor: the user's own choice, whatever
    /// the folder holds, so the folder is not asked about. It would read
    /// "Access blocked" in the App Store build.
    func testADisconnectedEntryIsNotAskedAboutItsFolder() {
        for notLookedAt in [false, true] {
            XCTAssertEqual(
                GeminiCollector.notReadyReason(
                    disconnected: true, ownTokensNotLookedAt: notLookedAt,
                    folder: { XCTFail("the folder was asked about"); return .notReady(.folderAccess) },
                    loginFileFound: { true }),
                .notConnected)
        }
    }

    /// With a keychain dialog up and this account's own tokens never read,
    /// nobody looked: nothing may be claimed.
    func testNothingIsClaimedWhileTheAccountsOwnTokensWereNotLookedAt() {
        for folder: CollectorNotReadyReason in [.notInstalled, .missingCredentials, .folderAccess] {
            XCTAssertEqual(reason(ownTokensNotLookedAt: true, folder: .notReady(folder)), .unknown)
        }
    }

    /// `readiness` asks in that order, for the folder that holds the
    /// Gemini CLI's login.
    func testReadinessUsesTheRuleForTheGeminiFolder() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/CLIPulseCore/Collectors/GeminiCollector.swift"),
            encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "public func readiness(config: ProviderConfig)"))
        let end = try XCTUnwrap(source.range(of: "static func notReadyReason(", range: start.upperBound..<source.endIndex))
        let body = source[start.upperBound..<end.lowerBound]
        XCTAssertTrue(body.contains("Self.notReadyReason("))
        XCTAssertTrue(body.contains("fromConfigDirectory(path: geminiHomePath())"))
        XCTAssertTrue(body.contains("disconnected: config.sharedCredentialFallbackDisabled == true"))
    }
}
#endif
