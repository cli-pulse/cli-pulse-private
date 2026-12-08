#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 1.65: the LoginItem helper used to delete the folder access the user had
/// granted to the app (Mac App Store build, background sync on).
///
/// Both processes read one app-group store. An app-scoped bookmark opens only
/// in the app that made it, so every resolve in the helper throws, and the
/// clean-up written for a bookmark that is broken for good then removed a good
/// one. The store here is a throwaway suite and the system calls are injected:
/// no test reads the real app group or asks for a real bookmark.
@MainActor
final class BookmarkManagerRoleTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private let home = "/Users/probe-1-65"

    override func setUp() async throws {
        suite = "clipulse.xctest.bookmarks.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private struct WillNotOpen: Error {}

    /// What another app's bookmark does (measured: `NSCocoaErrorDomain` 256).
    private func manager(
        _ role: BookmarkManager.Role, isSandboxed: Bool = true,
        resolve: @escaping (Data) throws -> (url: URL, isStale: Bool)
    ) -> BookmarkManager {
        var system = BookmarkManager.SystemAccess()
        system.make = { Data("made for \($0.path)".utf8) }
        system.resolve = resolve
        system.start = { _ in true }
        let defaults = self.defaults
        return BookmarkManager(role: role, isSandboxed: isSandboxed, system: system, store: { defaults })
    }

    private func grantHome() -> [String: String] {
        manager(.owner) { _ in throw WillNotOpen() }.storeBookmark(for: URL(fileURLWithPath: home))
        let stored = storedBookmarks()
        XCTAssertEqual(Array(stored.keys), [home], "the grant must be in the store before the test means anything")
        return stored
    }

    private func storedBookmarks() -> [String: String] {
        guard let data = defaults.data(forKey: BookmarkManager.bookmarksKey),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return [:] }
        return dict
    }

    /// 1.66: the session notebook watches the granted folders again when
    /// the grants change.
    func testOnlyTheAppAnnouncesAChangedGrant() {
        final class Count { var value = 0 }
        let posted = Count()
        let observer = NotificationCenter.default.addObserver(
            forName: BookmarkManager.grantsDidChange, object: nil, queue: nil) { _ in posted.value += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }

        manager(.reader) { _ in throw WillNotOpen() }.storeBookmark(for: URL(fileURLWithPath: home))
        XCTAssertEqual(posted.value, 0)
        _ = grantHome()
        XCTAssertEqual(posted.value, 1)
    }

    /// The bug. Without the role check the helper's first Codex or Gemini
    /// readiness question empties the store.
    func testTheHelperNeverRemovesAGrantItCannotOpen() {
        let granted = grantHome()
        var asked = 0
        let helper = manager(.reader) { _ in asked += 1; throw WillNotOpen() }

        XCTAssertNil(helper.resolveBookmark(for: home + "/.codex"))
        XCTAssertNil(helper.resolveBookmark(for: home))

        XCTAssertEqual(storedBookmarks(), granted)
        XCTAssertEqual(asked, 0, "the helper has nothing to gain from asking macOS")
        XCTAssertTrue(helper.hasAccess(to: home + "/.codex"), "it may still look a grant up")
    }

    /// If macOS ever opened one for the helper and called it stale, the helper
    /// would write back a bookmark only the helper can open.
    func testTheHelperNeverRewritesAStaleGrant() {
        let granted = grantHome()
        let home = self.home
        let helper = manager(.reader) { _ in (URL(fileURLWithPath: home), true) }

        XCTAssertNil(helper.resolveBookmark(for: home))
        helper.storeBookmark(for: URL(fileURLWithPath: home + "/other"))
        helper.revokeAccess(for: home)

        XCTAssertEqual(storedBookmarks(), granted)
    }

    /// The app keeps the 1.28 clean-up: its own bookmark that no longer opens
    /// must go, or Settings says "Granted" while the scan reads nothing.
    func testTheAppStillRemovesABookmarkThatNoLongerOpens() {
        _ = grantHome()
        let app = manager(.owner) { _ in throw WillNotOpen() }

        XCTAssertNil(app.resolveBookmark(for: home + "/.codex"))

        XCTAssertEqual(storedBookmarks(), [:])
        XCTAssertFalse(app.hasAccess(to: home))
    }

    /// The direct-download copy shares the bundle id and the app group with
    /// the App Store copy, so it is an owner too, and it is signed differently.
    /// Started once beside the App Store copy, it must leave that copy's grants
    /// as they are, whether they open for it or not. It asks macOS once, not at
    /// every lookup of every refresh: that is the main thread waiting.
    func testTheDirectDownloadAppNeverRemovesAGrantItCannotOpen() {
        let granted = grantHome()
        let home = self.home
        var asked = 0, opens = false
        let app = manager(.owner, isSandboxed: false) { _ in
            asked += 1
            if opens { return (URL(fileURLWithPath: home), false) }
            throw WillNotOpen()
        }

        XCTAssertNil(app.resolveBookmark(for: home + "/.codex"))
        XCTAssertNil(app.resolveBookmark(for: home + "/.gemini"))

        XCTAssertEqual(storedBookmarks(), granted)
        XCTAssertTrue(app.hasAccess(to: home))
        XCTAssertEqual(asked, 1, "it asks again at every lookup")

        // Granted here, the folder is this copy's to open.
        opens = true
        app.storeBookmark(for: URL(fileURLWithPath: home))
        XCTAssertEqual(app.resolveBookmark(for: home + "/.codex")?.path, home)
    }

    func testTheDirectDownloadAppNeverRewritesAStaleGrant() {
        // Not what `make` writes for the home folder, so a rewrite shows.
        let saved = [home: Data("made by the App Store copy".utf8).base64EncodedString()]
        defaults.set(try? JSONSerialization.data(withJSONObject: saved), forKey: BookmarkManager.bookmarksKey)
        let home = self.home
        let app = manager(.owner, isSandboxed: false) { _ in (URL(fileURLWithPath: home), true) }

        XCTAssertEqual(app.resolveBookmark(for: home)?.path, home)
        XCTAssertEqual(storedBookmarks(), saved)

        // The positive control: the app that owns it does write it back.
        let owner = manager(.owner) { _ in (URL(fileURLWithPath: home), true) }
        XCTAssertEqual(owner.resolveBookmark(for: home)?.path, home)
        XCTAssertEqual(storedBookmarks(), [home: Data("made for \(home)".utf8).base64EncodedString()])
    }

    func testTheAppOpensAndKeepsAGoodBookmark() {
        let granted = grantHome()
        let home = self.home
        let app = manager(.owner) { _ in (URL(fileURLWithPath: home), false) }

        XCTAssertEqual(app.resolveBookmark(for: home + "/.codex")?.path, home)
        XCTAssertEqual(storedBookmarks(), granted)
    }

    func testTheHelperIsRecognisedByItsBundleIdentifier() {
        XCTAssertEqual(BookmarkManager.Role.of(bundleIdentifier: "yyh.CLI-Pulse.helper"), .reader)
        XCTAssertEqual(BookmarkManager.Role.of(bundleIdentifier: "app.clipulse.qa.local.helper"), .reader)
        XCTAssertEqual(BookmarkManager.Role.of(bundleIdentifier: "yyh.CLI-Pulse"), .owner)
        XCTAssertEqual(BookmarkManager.Role.of(bundleIdentifier: nil), .owner)
    }

    /// A renamed helper would silently become an owner again, so the project's
    /// own identifiers are read here.
    func testEveryHelperIdentifierInTheProjectIsAReader() throws {
        let project = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("CLI Pulse Bar.xcodeproj/project.pbxproj")
        let text = try String(contentsOf: project, encoding: .utf8)
        let regex = try NSRegularExpression(pattern: #"PRODUCT_BUNDLE_IDENTIFIER = "?([^";]+)"?;"#)
        let all = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap { Range($0.range(at: 1), in: text).map { String(text[$0]) } }
        let helpers = Set(all.filter { $0.lowercased().hasSuffix("helper") })

        XCTAssertTrue(helpers.contains("yyh.CLI-Pulse.helper"), "found \(Set(all).sorted())")
        for helper in helpers {
            XCTAssertEqual(BookmarkManager.Role.of(bundleIdentifier: helper), .reader, helper)
        }
    }
}
#endif
