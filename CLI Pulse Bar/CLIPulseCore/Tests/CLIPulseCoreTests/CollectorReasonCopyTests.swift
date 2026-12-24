import XCTest
@testable import CLIPulseCore

/// 1.65: what the new reasons say, in every language: the next step names the
/// controls as the app shows them, so a renamed control fails here.
final class CollectorReasonCopyTests: XCTestCase {
    private var savedOverride: String?

    override func setUp() {
        super.setUp()
        savedOverride = LocaleOverrideStore.shared.override
    }

    override func tearDown() {
        LocaleOverrideStore.shared.set(savedOverride)
        super.tearDown()
    }

    func testTheHintsNameTheControlsAsTheAppDoes() throws {
        LocaleOverrideStore.shared.set("en")
        let english = [
            L10n.collectorStatus.needsCookie, L10n.collectorStatus.needsCookieHint("Cursor"),
            L10n.collectorStatus.noBrowserSession, L10n.collectorStatus.noBrowserSessionHint("Cursor"),
        ]
        XCTAssertGreaterThanOrEqual(LocaleOverrideStore.shippedLocalizations.count, 6)
        for localization in LocaleOverrideStore.shippedLocalizations {
            LocaleOverrideStore.shared.set(localization)
            let cookie = CollectorOutcomePresentation.of(.notReady(.needsCookie), providerName: "Cursor")
            let session = CollectorOutcomePresentation.of(.notReady(.noBrowserSession), providerName: "Cursor")
            let cookieHint = try XCTUnwrap(cookie.nextStep)
            let sessionHint = try XCTUnwrap(session.nextStep)

            for hint in [cookieHint, sessionHint] {
                for term in ["Cursor", L10n.providerConfig.cookieSource, L10n.providerConfig.cookieSourceManual] {
                    XCTAssertTrue(hint.localizedCaseInsensitiveContains(term), "\(localization): \"\(hint)\" does not name \"\(term)\"")
                }
            }
            XCTAssertTrue(sessionHint.contains(L10n.common.refresh), "\(localization): \(sessionHint)")
            XCTAssertTrue(sessionHint.contains("⌘R"), "\(localization): \(sessionHint)")

            for shown in [cookie, session] {
                XCTAssertEqual(shown.severity, .attention)
                XCTAssertNotEqual(shown.label, L10n.collectorStatus.authFailed, "\(localization): nothing was rejected")
                XCTAssertNotEqual(shown.label, L10n.collectorStatus.notSetUp, localization)
            }
            let shown = [cookie.label, cookieHint, session.label, sessionHint]
            XCTAssertFalse(shown.contains { $0.contains("collector_status.") }, "\(localization): a raw key: \(shown)")
            if localization != "en" {
                for (text, english) in zip(shown, english) {
                    XCTAssertNotEqual(text, english, "\(localization) shows the English text")
                }
            }
        }
    }

    /// 1.67: Codex renews its own sign-in, so the text names Codex, asks for
    /// nothing in CLI Pulse and is not a problem.
    func testAnExpiredCodexSignInWaitsForCodex() throws {
        LocaleOverrideStore.shared.set("en")
        let english = [
            L10n.collectorStatus.waitingFor("Codex"), L10n.collectorStatus.waitingForCodexHint,
            L10n.collectorStatus.lastRead("X"),
        ]
        for localization in LocaleOverrideStore.shippedLocalizations {
            LocaleOverrideStore.shared.set(localization)
            let shown = CollectorOutcomePresentation.of(.notReady(.loginExpired), providerName: "Codex")
            let hint = try XCTUnwrap(shown.nextStep)
            let age = L10n.collectorStatus.lastRead("X")
            XCTAssertEqual(shown.severity, .normal)
            for text in [shown.label, hint] {
                XCTAssertTrue(text.contains("Codex"), "\(localization): \(text)")
            }
            XCTAssertTrue(age.contains("X"), "\(localization): \(age)")
            for other in [L10n.collectorStatus.notSignedIn, L10n.collectorStatus.authFailed, L10n.collectorStatus.notSetUp] {
                XCTAssertNotEqual(shown.label, other, localization)
            }
            let texts = [shown.label, hint, age]
            XCTAssertFalse(texts.contains { $0.contains("collector_status.") }, "\(localization): a raw key: \(texts)")
            if localization != "en" {
                for (text, english) in zip(texts, english) {
                    XCTAssertNotEqual(text, english, "\(localization) shows the English text")
                }
            }
        }
    }

    /// No folder access in the App Store build reads as the grant it needs.
    func testNoFolderAccessReadsAsAccessBlocked() {
        let shown = CollectorOutcomePresentation.of(.notReady(.folderAccess), providerName: "Codex")
        XCTAssertEqual(shown.label, L10n.collectorStatus.accessBlocked)
        XCTAssertEqual(shown.nextStep, L10n.collectorStatus.accessBlockedHint)
        XCTAssertEqual(shown.severity, .attention)
    }
}
