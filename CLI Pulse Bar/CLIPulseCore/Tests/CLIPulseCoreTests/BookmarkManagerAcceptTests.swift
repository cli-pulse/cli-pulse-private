#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 1.65 (A3): what happens to the chosen folders. A grant counts only when its
/// bookmark was made, opened and saved, and until then an earlier grant of the
/// same folder keeps working.
///
/// The store is a throwaway suite and the system calls are injected: no panel,
/// no real bookmark, no app group.
@MainActor
final class BookmarkManagerAcceptTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private let home = "/Users/probe-1-65"

    override func setUp() async throws {
        suite = "clipulse.xctest.accept.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private struct Refused: Error {}

    /// macOS, for bookmarks. Each one made is different, so a rewrite shows.
    private final class FakeSystem {
        var made = 0, resolved = 0
        var refusesToMake: Set<String> = []
        var refusesToResolve: Set<String> = []
        var refusesToStart: Set<String> = []

        var access: BookmarkManager.SystemAccess {
            var system = BookmarkManager.SystemAccess()
            system.make = { url in
                if self.refusesToMake.contains(url.path) { throw Refused() }
                self.made += 1
                return Data("\(self.made) \(url.path)".utf8)
            }
            system.resolve = { data in
                self.resolved += 1
                let path = String(decoding: data, as: UTF8.self).split(separator: " ", maxSplits: 1).last.map(String.init) ?? ""
                if self.refusesToResolve.contains(path) { throw Refused() }
                return (URL(fileURLWithPath: path), false)
            }
            system.start = { !self.refusesToStart.contains($0.path) }
            return system
        }
    }

    private func manager(
        _ system: FakeSystem, role: BookmarkManager.Role = .owner, saves: Bool = true
    ) -> BookmarkManager {
        let defaults = self.defaults
        return BookmarkManager(role: role, isSandboxed: true, system: system.access, store: { saves ? defaults : nil })
    }

    private var roots: FolderPick.Roots {
        FolderPick.Roots(
            home: home, logs: [home + "/.codex/sessions", home + "/.claude/projects"], others: [home + "/.gemini"])
    }

    private func accept(_ paths: [String], _ request: FolderRequest, _ app: BookmarkManager) -> FolderRequestAnswer {
        app.accept(paths.map { URL(fileURLWithPath: $0) }, for: request, roots: roots)
    }

    private func stored() -> [String: String] {
        guard let data = defaults.data(forKey: BookmarkManager.bookmarksKey),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return [:] }
        return dict
    }

    func testAGrantIsSavedAndOpenAtOnce() {
        let system = FakeSystem()
        let app = manager(system)

        XCTAssertEqual(accept([home], .home, app), .granted)

        XCTAssertEqual(Array(stored().keys), [home])
        let asked = system.resolved
        XCTAssertEqual(app.resolveBookmark(for: home + "/.codex/sessions")?.path, home)
        XCTAssertEqual(system.resolved, asked, "it was saved and not opened: the scan right after it reads nothing")
    }

    func testAWrongFolderAndACancelTouchNothing() {
        let system = FakeSystem()
        let app = manager(system)

        XCTAssertEqual(accept([home + "/Documents"], .home, app), .wrongFolder)
        XCTAssertEqual(accept([home], .toolFolders, app), .wrongFolder)
        XCTAssertEqual(accept([], .home, app), .cancelled)

        XCTAssertEqual(system.made, 0)
        XCTAssertEqual(stored(), [:])
    }

    /// The home folder is granted and works; the person grants it again, and
    /// macOS refuses once. The grant they had must still be there, and open.
    func testARefusedSecondGrantLeavesTheFirstAsItWas() {
        for (what, refuse) in [
            ("made", { $0.refusesToMake = [$1] }),
            ("resolved", { $0.refusesToResolve = [$1] }),
            ("opened", { $0.refusesToStart = [$1] }),
        ] as [(String, (FakeSystem, String) -> Void)] {
            defaults.removeObject(forKey: BookmarkManager.bookmarksKey)
            let system = FakeSystem()
            let app = manager(system)
            XCTAssertEqual(accept([home], .home, app), .granted)
            let before = stored()
            XCTAssertEqual(before.count, 1, "control")

            refuse(system, home)
            XCTAssertEqual(accept([home], .home, app), .failed, "not \(what)")

            XCTAssertEqual(stored(), before, "not \(what): the good bookmark was replaced or removed")
            let asked = system.resolved
            XCTAssertEqual(app.resolveBookmark(for: home + "/.claude/projects")?.path, home, "not \(what)")
            XCTAssertEqual(system.resolved, asked, "not \(what): the open folder was closed")
        }
    }

    func testAFirstGrantThatDoesNotOpenIsNotSaved() {
        let system = FakeSystem()
        system.refusesToStart = [home]
        XCTAssertEqual(accept([home], .home, manager(system)), .failed)
        XCTAssertEqual(stored(), [:])
    }

    func testAGrantThatIsNotSavedIsNotAGrant() {
        let app = manager(FakeSystem(), saves: false)
        XCTAssertEqual(accept([home], .home, app), .failed)
        XCTAssertNil(app.resolveBookmark(for: home), "it is gone at the next launch, so it must not look granted now")
    }

    /// What is left decides the answer.
    func testOneOfTwoFoldersFails() {
        let claude = home + "/.claude", codex = home + "/.codex", gemini = home + "/.gemini"
        let system = FakeSystem()
        system.refusesToMake = [codex]
        XCTAssertEqual(accept([claude, codex], .toolFolders, manager(system)), .granted)
        XCTAssertEqual(Array(stored().keys), [claude])

        XCTAssertEqual(accept([codex, gemini], .toolFolders, manager(system)), .grantedOther)
        XCTAssertEqual(Set(stored().keys), [claude, gemini])
    }

    /// "Macintosh HD" can be chosen. Until 1.64 it was saved under a key no
    /// lookup ever reached.
    func testTheWholeDiskIsAGrantThatIsFound() {
        let system = FakeSystem()
        XCTAssertEqual(accept(["/"], .home, manager(system)), .granted)

        let relaunched = manager(system)
        XCTAssertTrue(relaunched.hasAccess(to: home + "/.codex"))
        XCTAssertEqual(relaunched.resolveBookmark(for: home + "/.codex")?.path, "/")
    }

    func testTheHelperGrantsNothing() {
        let system = FakeSystem()
        XCTAssertEqual(accept([home], .home, manager(system, role: .reader)), .failed)
        XCTAssertEqual(system.made, 0)
    }
}
#endif
