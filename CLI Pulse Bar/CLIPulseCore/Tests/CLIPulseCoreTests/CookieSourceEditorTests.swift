import XCTest
@testable import CLIPulseCore

/// 1.65: the provider editor offers Automatic only where a browser's cookies
/// can be read, and shows the paste field where they cannot.
final class CookieSourceEditorTests: XCTestCase {

    func testAutomaticIsOfferedOnlyWhereBrowsersCanBeRead() {
        XCTAssertEqual(CookieSource.offered(readsBrowserStores: true), CookieSource.allCases)
        XCTAssertEqual(CookieSource.offered(readsBrowserStores: false), [.safari, .chrome, .firefox, .manual])
    }

    func testTheSelectionShownForASavedChoice() {
        func shown(_ saved: CookieSource?, _ kind: ProviderKind, reads: Bool) -> CookieSource? {
            CookieSource.editorSelection(saved: saved, kind: kind, readsBrowserStores: reads)
        }
        // The direct download: as before 1.65.
        XCTAssertEqual(shown(nil, .cursor, reads: true), .automatic)
        XCTAssertNil(shown(nil, .perplexity, reads: true))
        // The App Store build: Cursor, never set, and any saved Automatic.
        XCTAssertEqual(shown(nil, .cursor, reads: false), .manual)
        XCTAssertEqual(shown(.automatic, .cursor, reads: false), .manual)
        XCTAssertEqual(shown(.automatic, .perplexity, reads: false), .manual)
        XCTAssertNil(shown(nil, .perplexity, reads: false), "a provider that never imports by default was changed")
        // A choice that reads no browser is the user's, in both.
        for reads in [true, false] {
            for saved: CookieSource in [.manual, .safari, .chrome, .firefox] {
                XCTAssertEqual(shown(saved, .cursor, reads: reads), saved)
            }
        }
        // What is shown is always something the menu offers.
        for saved: CookieSource? in [.automatic, .manual, .safari, .chrome, .firefox] {
            for reads in [true, false] {
                let selected = shown(saved, .cursor, reads: reads)
                XCTAssertTrue(CookieSource.offered(readsBrowserStores: reads).contains { $0 == selected })
            }
        }
    }
}
