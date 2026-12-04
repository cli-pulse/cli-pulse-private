#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// The Mac sign-in's texts, in every language the app ships.
final class MacSignInCopyTests: XCTestCase {

    private var savedLanguage: String?

    override func setUp() {
        super.setUp()
        savedLanguage = LocaleOverrideStore.shared.override
    }

    override func tearDown() {
        LocaleOverrideStore.shared.set(savedLanguage)
        super.tearDown()
    }

    private func inEveryLanguage(_ check: (String) -> Void) {
        XCTAssertEqual(LocaleOverrideStore.shippedLocalizations.count, 6)
        for language in LocaleOverrideStore.shippedLocalizations {
            LocaleOverrideStore.shared.set(language)
            check(language)
        }
    }

    private var everyLine: [String] {
        [
            L10n.macSignIn.sameAccountHint, L10n.macSignIn.appleElsewhereHint, L10n.macSignIn.windowTitle,
            L10n.macSignIn.waitingBrowser("Google"), L10n.macSignIn.waitingApple, L10n.macSignIn.finishing,
            L10n.macSignIn.doneTitle, L10n.macSignIn.doneAccount("a@example.test"), L10n.macSignIn.doneBody,
            L10n.macSignIn.failedTitle,
        ]
    }

    func test_the_lookup_works() {
        LocaleOverrideStore.shared.set("ja")
        XCTAssertEqual(L10n.macSignIn.finishing, "サインイン中…")
    }

    /// Someone who signed up with Apple and uses the Developer ID build is sent
    /// to the iPhone's Settings › Linked Accounts, so the sentence has to use
    /// the names that are on that screen.
    func test_the_apple_hint_names_what_the_iphone_shows() {
        inEveryLanguage { language in
            let hint = L10n.macSignIn.appleElsewhereHint
            for name in [L10n.settings.title, L10n.account.linkedAccounts, "Google", "GitHub", "App Store", "iPhone"] {
                XCTAssertTrue(hint.contains(name), "\(language): \(name)")
            }
        }
    }

    func test_the_lines_carry_their_values_and_no_raw_key() {
        inEveryLanguage { language in
            XCTAssertTrue(L10n.macSignIn.waitingBrowser("Google").contains("Google"), language)
            XCTAssertTrue(L10n.macSignIn.doneAccount("a@example.test").contains("a@example.test"), language)
            for line in everyLine {
                XCTAssertFalse(line.isEmpty || line.contains("mac_sign_in") || line.contains("%@"), "\(language): \(line)")
            }
        }
    }

    /// App Review 2.3.10.
    func test_no_line_names_another_platform() {
        inEveryLanguage { language in
            for line in everyLine {
                for platform in ["Android", "Windows", "Linux"] {
                    XCTAssertFalse(line.contains(platform), "\(language): \(line)")
                }
            }
        }
    }
}
#endif
