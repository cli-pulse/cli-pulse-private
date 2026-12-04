#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// 1.65: what the App Store build may say about a tool's folder rests on two
/// questions, whether a grant opens here and whether one is on file, and the
/// collectors ask them off the main actor.
///
/// A throwaway suite stands in for the app group; no bookmark is made or
/// opened.
final class FolderGrantTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private let home = "/Users/probe-1-65"

    override func setUpWithError() throws {
        suite = "clipulse.xctest.folder-grants.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func store(_ folders: [String]) throws {
        let stored = Dictionary(uniqueKeysWithValues: folders.map { ($0, Data($0.utf8).base64EncodedString()) })
        defaults.set(try JSONSerialization.data(withJSONObject: stored), forKey: BookmarkManager.bookmarksKey)
    }

    // MARK: - The three answers

    func testAGrantThatDoesNotOpenIsNotTheSameAsNoGrant() {
        XCTAssertEqual(SandboxFileAccess.grant(opened: true, isOnFile: { XCTFail("asked for nothing"); return false }), .open)
        XCTAssertEqual(SandboxFileAccess.grant(opened: false, isOnFile: { true }), .unusable)
        XCTAssertEqual(SandboxFileAccess.grant(opened: false, isOnFile: { false }), .notGranted)
    }

    // MARK: - The lookup

    /// Every case `testTheLookup` and the agreement test walk.
    private static func cases(_ home: String) -> [(stored: [String], folder: String, covered: Bool)] {
        [
            ([home], home + "/.codex", true),
            ([home], home, true),
            ([home + "/.codex"], home + "/.codex/", true),
            // The session logs' grant is for costs: the sign-in beside them
            // stays out of reach.
            ([home + "/.codex/sessions"], home + "/.codex", false),
            ([home + "/.gemini"], home + "/.codex", false),
            // A longer name is not a folder inside.
            (["/Users/probe-1"], home + "/.codex", false),
            // A key stored before 1.9.4, with its slash.
            ([home + "/.codex/"], home + "/.codex", true),
            ([], home + "/.codex", false),
        ]
    }

    func testTheLookup() throws {
        for (stored, folder, covered) in Self.cases(home) {
            try store(stored)
            XCTAssertEqual(BookmarkManager.hasGrant(covering: folder, in: defaults), covered, "\(stored) for \(folder)")
        }
        defaults.removeObject(forKey: BookmarkManager.bookmarksKey)
        XCTAssertFalse(BookmarkManager.hasGrant(covering: home, in: defaults))
        XCTAssertFalse(BookmarkManager.hasGrant(covering: home, in: nil))
    }

    /// Settings and the collectors must not disagree about one folder.
    @MainActor
    func testSettingsAndTheCollectorsUseOneRule() throws {
        let defaults = self.defaults
        let manager = BookmarkManager(role: .owner, isSandboxed: true, store: { defaults })
        for (stored, folder, _) in Self.cases(home) {
            try store(stored)
            XCTAssertEqual(manager.hasAccess(to: folder), BookmarkManager.hasGrant(covering: folder, in: defaults),
                           "\(stored) for \(folder)")
        }
    }

    /// The collector pass runs off the main thread, and the lookup must not
    /// wait for it: here the main thread is held until the answer is in.
    @MainActor
    func testTheLookupDoesNotWaitForTheMainThread() throws {
        try store([home])
        let answered = DispatchSemaphore(value: 0)
        let folder = home + "/.codex"
        nonisolated(unsafe) let defaults = self.defaults
        nonisolated(unsafe) var covered = false
        DispatchQueue.global().async {
            covered = BookmarkManager.hasGrant(covering: folder, in: defaults)
            answered.signal()
        }
        XCTAssertEqual(answered.wait(timeout: .now() + 2), .success, "the lookup waited for the main thread")
        XCTAssertTrue(covered)
    }
}
#endif
