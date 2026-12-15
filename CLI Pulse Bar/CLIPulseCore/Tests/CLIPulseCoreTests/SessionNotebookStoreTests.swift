import Combine
import XCTest
@testable import CLIPulseCore

#if os(macOS)
/// 1.66 (D): the user's notes, in a temporary folder. Keys and text are made up.
@MainActor
final class SessionNotebookStoreTests: XCTestCase {
    private var folder: URL!
    private var file: URL { folder.appendingPathComponent(SessionNotebookStore.fileName) }

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionNotebookStoreTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try? FileManager.default.removeItem(at: folder)
    }

    private func makeFolder() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private func chmod(_ url: URL, _ mode: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    /// Written longer ago than a write takes.
    private func age(_ url: URL) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-2 * SessionNotebookStore.temporaryAge)], ofItemAtPath: url.path)
    }

    private func asideCopies() -> [String] {
        names().filter { $0.hasPrefix("notebook-v1.unreadable-") }
    }

    private func names() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    func test_notes_are_kept_privately_for_the_next_launch() throws {
        let store = SessionNotebookStore(directory: folder)
        defer {
            let folderMode = (try? FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions]) as? NSNumber
            XCTAssertEqual((folderMode?.intValue ?? 0) & 0o777, 0o700, "a folder it makes is the user's alone")
        }
        store.setNextStep("write the release notes", for: "claude:-tmp-demo/s-1")
        store.setPinned(true, for: "codex:t-1")
        store.setProjectNote("ship on Monday\nafter the review", for: "/tmp/demo")

        let again = SessionNotebookStore(directory: folder)
        XCTAssertEqual(again.note(for: "claude:-tmp-demo/s-1").nextStep, "write the release notes")
        XCTAssertTrue(again.note(for: "codex:t-1").pinned)
        XCTAssertEqual(again.projectNote(for: "/tmp/demo"), "ship on Monday\nafter the review")
        let mode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(mode.intValue & 0o777, 0o600)
        XCTAssertEqual(names(), [SessionNotebookStore.fileName], "no temporary file left")
    }

    func test_a_next_step_is_one_line_within_the_limit() {
        let store = SessionNotebookStore(directory: folder)
        store.setNextStep("  first line\nsecond line\r\n", for: "k")
        XCTAssertEqual(store.note(for: "k").nextStep, "first line second line")
        store.setNextStep(String(repeating: "é", count: 250), for: "k")
        XCTAssertEqual(store.note(for: "k").nextStep.count, SessionNotebook.nextStepLimit)
        store.setNextStep(String(repeating: "a", count: 199) + " b", for: "k")
        XCTAssertEqual(store.notebook.sessions["k"]?.nextStep, String(repeating: "a", count: 199), "no space kept at the cut")
        store.setProjectNote(String(repeating: "x", count: 6000), for: "p")
        XCTAssertEqual(store.projectNote(for: "p").count, SessionNotebook.projectNoteLimit)
    }

    func test_a_note_cleared_of_everything_is_dropped() {
        let store = SessionNotebookStore(directory: folder)
        store.setNextStep("look at the logs", for: "k")
        store.setDone(true, for: "k")
        store.setNextStep("", for: "k")
        XCTAssertNotNil(store.notebook.sessions["k"], "still done")
        store.setDone(false, for: "k")
        XCTAssertNil(store.notebook.sessions["k"])
        store.setProjectNote("  \n", for: "p")
        XCTAssertNil(store.notebook.projects["p"])
    }

    func test_a_note_follows_its_session_to_a_continued_log() {
        let store = SessionNotebookStore(directory: folder)
        store.setNextStep("rerun the tests", for: "claude:-tmp-demo/old")
        // The session went on in a new log: its digest keeps the old key as an alias.
        XCTAssertEqual(store.note(for: "claude:-tmp-demo/new", aliases: ["claude:-tmp-demo/old"]).nextStep, "rerun the tests")
        store.setPinned(true, for: "claude:-tmp-demo/new", aliases: ["claude:-tmp-demo/old"])
        XCTAssertEqual(store.notebook.sessions.keys.sorted(), ["claude:-tmp-demo/new"], "moved, not copied")
        XCTAssertEqual(store.note(for: "claude:-tmp-demo/new"), .init(nextStep: "rerun the tests", pinned: true))
    }

    func test_a_file_a_newer_app_wrote_is_never_written_over() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let newer = Data(#"{"version":2,"sessions":{},"projects":{},"tags":[]}"#.utf8)
        try newer.write(to: file)
        let store = SessionNotebookStore(directory: folder)
        XCTAssertTrue(store.isReadOnly)
        store.setNextStep("lost?", for: "k")
        store.setProjectNote("lost?", for: "p")
        XCTAssertEqual(try Data(contentsOf: file), newer)
        XCTAssertEqual(store.note(for: "k").nextStep, "")
    }

    func test_an_unreadable_file_is_kept_aside() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let damaged = Data(#"{"version":1,"sessions":{"k":{"nextStep":"#.utf8)
        try damaged.write(to: file)
        let store = SessionNotebookStore(directory: folder)
        XCTAssertFalse(store.isReadOnly)
        XCTAssertEqual(store.notebook, SessionNotebook())
        let aside = try XCTUnwrap(names().first { $0.hasPrefix("notebook-v1.unreadable-") })
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(aside)), damaged)
        store.setNextStep("start again", for: "k")
        XCTAssertEqual(SessionNotebookStore(directory: folder).note(for: "k").nextStep, "start again")
    }

    func test_a_write_cut_short_leaves_the_last_file_whole() throws {
        let store = SessionNotebookStore(directory: folder)
        store.setNextStep("kept", for: "k")
        // What a process killed while writing leaves behind: a partial temporary file.
        let dead = folder.appendingPathComponent(".\(SessionNotebookStore.fileName).dead")
        let deadAside = folder.appendingPathComponent(".notebook-v1.unreadable-0a1b2c.json.dead")
        let ahead = folder.appendingPathComponent(".\(SessionNotebookStore.fileName).ahead")
        try Data("{\"version\":1,\"sess".utf8).write(to: dead)
        try Data("{".utf8).write(to: deadAside)
        try Data("{".utf8).write(to: ahead)
        try age(dead)
        try age(deadAside)
        // Written before the clock was set back.
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(2 * SessionNotebookStore.temporaryAge)], ofItemAtPath: ahead.path)
        XCTAssertEqual(SessionNotebookStore(directory: folder).note(for: "k").nextStep, "kept")
        XCTAssertEqual(names(), [SessionNotebookStore.fileName], "what the cut-short writes left is gone")
    }

    func test_a_temporary_file_being_written_now_is_left_alone() throws {
        let store = SessionNotebookStore(directory: folder)
        store.setNextStep("kept", for: "k")
        // Another process's write, under way.
        let live = folder.appendingPathComponent(".\(SessionNotebookStore.fileName).live")
        try Data("{".utf8).write(to: live)
        XCTAssertEqual(SessionNotebookStore(directory: folder).note(for: "k").nextStep, "kept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.path))
    }

    func test_delete_all_removes_the_file() {
        let store = SessionNotebookStore(directory: folder)
        store.setNextStep("gone soon", for: "k")
        store.setProjectNote("gone soon", for: "p")
        XCTAssertTrue(store.deleteAll())
        XCTAssertEqual(store.notebook, SessionNotebook())
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(SessionNotebookStore(directory: folder).notebook, SessionNotebook())
    }

    func test_delete_all_removes_copies_kept_aside_and_leftover_writes_but_nothing_else() throws {
        try makeFolder()
        try Data("not json".utf8).write(to: file)
        let other = folder.appendingPathComponent("session-digests-v1.json")
        try Data("{}".utf8).write(to: other)
        let store = SessionNotebookStore(directory: folder)
        XCTAssertEqual(asideCopies().count, 1)
        store.setNextStep("gone soon", for: "k")
        try Data("{".utf8).write(to: folder.appendingPathComponent(".\(SessionNotebookStore.fileName).dead"))

        XCTAssertTrue(store.deleteAll())
        XCTAssertEqual(names(), ["session-digests-v1.json"], "only the notebook's own files go")
        XCTAssertEqual(store.notebook, SessionNotebook())
    }

    func test_delete_all_lets_a_read_only_store_start_again() throws {
        try makeFolder()
        try Data(#"{"version":2,"sessions":{}}"#.utf8).write(to: file)
        let store = SessionNotebookStore(directory: folder)
        XCTAssertTrue(store.isReadOnly)
        XCTAssertTrue(store.deleteAll())
        XCTAssertFalse(store.isReadOnly)
        store.setNextStep("a fresh start", for: "k")
        XCTAssertEqual(SessionNotebookStore(directory: folder).note(for: "k").nextStep, "a fresh start")
    }

    func test_delete_all_says_when_something_could_not_be_removed() throws {
        let store = SessionNotebookStore(directory: folder)
        store.setNextStep("still here", for: "k")
        try chmod(folder, 0o500)
        XCTAssertFalse(store.deleteAll())
        XCTAssertEqual(store.note(for: "k").nextStep, "still here", "what is left is read again")
    }

    func test_delete_all_tells_open_editors() {
        let store = SessionNotebookStore(directory: folder)
        store.setProjectNote("gone soon", for: "p")
        XCTAssertEqual(store.deletions, 0)
        store.deleteAll()
        XCTAssertEqual(store.deletions, 1)
    }

    // MARK: - Two copies of the app

    func test_a_change_keeps_what_another_copy_of_the_app_wrote() {
        let one = SessionNotebookStore(directory: folder)
        let two = SessionNotebookStore(directory: folder)
        one.setNextStep("from one", for: "a")
        two.setProjectNote("from two", for: "/work/app")
        one.setPinned(true, for: "b")
        let saved = SessionNotebookStore(directory: folder).notebook
        XCTAssertEqual(saved.sessions, ["a": .init(nextStep: "from one"), "b": .init(pinned: true)])
        XCTAssertEqual(saved.projects, ["/work/app": "from two"])
    }

    func test_a_change_does_not_bring_back_what_another_copy_deleted() {
        let one = SessionNotebookStore(directory: folder)
        one.setNextStep("gone", for: "a")
        let two = SessionNotebookStore(directory: folder)
        two.deleteAll()
        one.setPinned(true, for: "b")
        XCTAssertEqual(SessionNotebookStore(directory: folder).notebook.sessions, ["b": .init(pinned: true)])
    }

    // MARK: - Notes of continued sessions

    func test_notes_kept_under_two_earlier_keys_are_merged_not_lost() {
        let store = SessionNotebookStore(directory: folder)
        store.setNextStep("rebase the branch", for: "claude:-tmp-demo/first")
        store.setDone(true, for: "claude:-tmp-demo/first")
        store.setNextStep("answer the review", for: "claude:-tmp-demo/second")
        store.setPinned(true, for: "claude:-tmp-demo/second")
        let aliases = ["claude:-tmp-demo/first", "claude:-tmp-demo/second"]

        let merged = store.note(for: "claude:-tmp-demo/third", aliases: aliases)
        XCTAssertEqual(merged, .init(nextStep: "rebase the branch · answer the review", pinned: true, done: true))

        store.setDone(false, for: "claude:-tmp-demo/third", aliases: aliases)
        XCTAssertEqual(store.notebook.sessions.keys.sorted(), ["claude:-tmp-demo/third"])
        XCTAssertEqual(store.note(for: "claude:-tmp-demo/third"),
                       .init(nextStep: "rebase the branch · answer the review", pinned: true, done: false))
    }

    func test_a_sessions_own_note_and_an_earlier_one_are_both_kept() {
        let store = SessionNotebookStore(directory: folder)
        store.setNextStep("same words", for: "codex:old")
        store.setNextStep("own words", for: "codex:new")
        store.setNextStep("same words", for: "codex:older")
        XCTAssertEqual(store.note(for: "codex:new", aliases: ["codex:old", "codex:older"]).nextStep,
                       "own words · same words", "the same step once")
        // A note merged before holds its steps joined.
        store.setPinned(true, for: "codex:new", aliases: ["codex:old"])
        XCTAssertEqual(store.note(for: "codex:new", aliases: ["codex:older"]).nextStep, "own words · same words")
    }

    private func digest(_ key: String, after aliases: [String]) -> SessionDigest {
        SessionDigest(key: key, aliasKeys: aliases, tool: .claude, sessionId: key,
                      state: .idle, stateSince: .distantPast, lastActivity: .distantPast,
                      origin: .terminal, logPaths: [])
    }

    /// A card writes what was typed in it when it goes, which is after its
    /// note moved to the session that continued its own.
    func test_a_late_write_replaces_the_note_that_moved() {
        let store = SessionNotebookStore(directory: folder)
        store.setNextStep("on Tuesday", for: "a")
        store.adopt([digest("b", after: ["a"])])
        store.setNextStep("on Wednesday", for: "a")
        XCTAssertEqual(store.notebook.sessions, ["b": .init(nextStep: "on Wednesday")])
        // As long as the note it replaces: nothing typed is cut.
        let half = String(repeating: "x", count: SessionNotebook.nextStepLimit)
        store.setNextStep(half, for: "c")
        store.setNextStep(half.uppercased(), for: "d")
        store.adopt([digest("e", after: ["c", "d"])])
        let joined = store.note(for: "e").nextStep
        XCTAssertGreaterThan(joined.count, SessionNotebook.nextStepLimit)
        store.setNextStep(String(joined.reversed()), for: "c")
        XCTAssertEqual(store.note(for: "e").nextStep, String(joined.reversed()))
        // The continued session gone, the earlier one is its own again.
        store.adopt([digest("a", after: [])])
        store.setNextStep("on Friday", for: "a")
        XCTAssertEqual(store.notebook.sessions["a"], .init(nextStep: "on Friday"))
    }

    /// Each log names only the one before it, and the earliest leaves the 30
    /// days first.
    func test_a_note_moves_along_a_chain_whose_earlier_logs_go() {
        let store = SessionNotebookStore(directory: folder)
        store.setNextStep("rerun the tests", for: "a")
        store.adopt([digest("b", after: ["a"]), digest("other", after: [])])
        store.adopt([digest("c", after: ["b"])])
        XCTAssertEqual(store.notebook.sessions, ["c": .init(nextStep: "rerun the tests")])
        XCTAssertEqual(SessionNotebookStore(directory: folder).notebook, store.notebook, "written")
    }

    func test_merged_steps_are_kept_whole() {
        let store = SessionNotebookStore(directory: folder)
        let own = String(repeating: "a", count: SessionNotebook.nextStepLimit)
        store.setNextStep(own, for: "k1")
        store.setNextStep("buy milk", for: "k2")
        XCTAssertEqual(store.note(for: "k1", aliases: ["k2"]).nextStep, own + " · buy milk")
        store.setPinned(true, for: "k1", aliases: ["k2"])
        XCTAssertEqual(SessionNotebookStore(directory: folder).note(for: "k1"),
                       .init(nextStep: own + " · buy milk", pinned: true), "the earlier note is not lost")
        // A typo fixed in the merged note: nothing of it is cut.
        store.setNextStep(own + " · buy eggs", for: "k1")
        XCTAssertEqual(store.note(for: "k1").nextStep, own + " · buy eggs")
        store.setNextStep(String(repeating: "x", count: 300), for: "k1")
        XCTAssertEqual(store.note(for: "k1").nextStep.count, (own + " · buy eggs").count, "as long as the merged note, no more")
    }

    func test_a_digest_carries_its_earlier_keys() {
        let store = SessionNotebookStore(directory: folder)
        store.setNextStep("check the logs", for: "claude:-tmp-demo/old")
        let digest = SessionDigest(
            key: "claude:-tmp-demo/new", aliasKeys: ["claude:-tmp-demo/old"], tool: .claude, sessionId: "new",
            state: .idle, stateSince: Date(timeIntervalSince1970: 0), lastActivity: Date(timeIntervalSince1970: 0),
            origin: .terminal, logPaths: [])
        XCTAssertEqual(store.note(for: digest).nextStep, "check the logs")
        store.setPinned(true, for: digest)
        XCTAssertEqual(store.notebook.sessions, ["claude:-tmp-demo/new": .init(nextStep: "check the logs", pinned: true)])
        store.setNextStep("old note", for: "claude:-tmp-demo/old")
        store.setDone(true, for: digest)
        XCTAssertEqual(store.notebook.sessions.keys.sorted(), ["claude:-tmp-demo/new"])
        store.setNextStep("old note", for: "claude:-tmp-demo/old")
        store.setNextStep("ship it", for: digest)
        XCTAssertEqual(store.notebook.sessions, ["claude:-tmp-demo/new": .init(nextStep: "ship it", pinned: true, done: true)])
    }

    // MARK: - Files it cannot read or write

    func test_a_file_that_cannot_be_read_now_is_never_written_over() throws {
        try makeFolder()
        let notes = Data(#"{"version":1,"sessions":{"k":{"nextStep":"kept","pinned":false,"done":false}},"projects":{}}"#.utf8)
        try notes.write(to: file)
        try chmod(file, 0o000)
        let store = SessionNotebookStore(directory: folder)
        XCTAssertTrue(store.isReadOnly)
        store.setNextStep("would replace it", for: "k2")
        try chmod(file, 0o600)
        XCTAssertEqual(try Data(contentsOf: file), notes)
        XCTAssertEqual(asideCopies(), [], "not taken for damaged")
    }

    func test_a_file_readable_again_is_read_on_retry() throws {
        try makeFolder()
        try Data(#"{"version":1,"sessions":{"k":{"nextStep":"kept"}}}"#.utf8).write(to: file)
        try chmod(file, 0o000)
        let store = SessionNotebookStore(directory: folder)
        XCTAssertTrue(store.isReadOnly)
        try chmod(file, 0o600)
        store.retryIfReadOnly()
        XCTAssertFalse(store.isReadOnly)
        XCTAssertEqual(store.note(for: "k").nextStep, "kept")
        store.setPinned(true, for: "k")
        XCTAssertEqual(SessionNotebookStore(directory: folder).note(for: "k"), .init(nextStep: "kept", pinned: true))
    }

    func test_retry_after_a_newer_apps_file_stays_read_only_without_flicker() throws {
        try makeFolder()
        let newer = Data(#"{"version":2,"sessions":{}}"#.utf8)
        try newer.write(to: file)
        let store = SessionNotebookStore(directory: folder)
        XCTAssertTrue(store.isReadOnly)
        var seen: [Bool] = []
        let watch = store.$isReadOnly.dropFirst().sink { seen.append($0) }
        var changed = 0
        let notes = store.$notebook.dropFirst().sink { _ in changed += 1 }
        store.retryIfReadOnly()
        watch.cancel()
        notes.cancel()
        XCTAssertTrue(store.isReadOnly)
        XCTAssertEqual(seen, [], "the banner neither goes nor comes back")
        XCTAssertEqual(changed, 0)
        XCTAssertEqual(try Data(contentsOf: file), newer)
    }

    func test_retry_after_a_copy_could_not_be_kept_aside() throws {
        try makeFolder()
        let damaged = Data(#"{"version":1,"sess"#.utf8)
        try damaged.write(to: file)
        try chmod(folder, 0o500)
        let store = SessionNotebookStore(directory: folder)
        XCTAssertTrue(store.isReadOnly)
        try chmod(folder, 0o700)
        store.retryIfReadOnly()
        XCTAssertFalse(store.isReadOnly)
        XCTAssertEqual(asideCopies().count, 1)
        store.setNextStep("start again", for: "k")
        XCTAssertEqual(SessionNotebookStore(directory: folder).note(for: "k").nextStep, "start again")
    }

    func test_retry_leaves_a_working_store_alone() {
        let store = SessionNotebookStore(directory: folder)
        store.setNextStep("in memory", for: "k")
        try? FileManager.default.removeItem(at: file)
        store.retryIfReadOnly()
        XCTAssertEqual(store.note(for: "k").nextStep, "in memory")
    }

    func test_a_damaged_file_that_cannot_be_kept_aside_is_never_written_over() throws {
        try makeFolder()
        let damaged = Data(#"{"version":1,"sess"#.utf8)
        try damaged.write(to: file)
        try chmod(folder, 0o500)
        let store = SessionNotebookStore(directory: folder)
        XCTAssertTrue(store.isReadOnly)
        try chmod(folder, 0o700)
        store.setNextStep("would replace it", for: "k")
        XCTAssertEqual(try Data(contentsOf: file), damaged)
    }

    func test_the_same_damaged_file_is_kept_aside_once() throws {
        try makeFolder()
        try Data(#"{"version":"one"}"#.utf8).write(to: file)
        _ = SessionNotebookStore(directory: folder)
        _ = SessionNotebookStore(directory: folder)
        XCTAssertEqual(asideCopies().count, 1)
        try Data(#"{"version":"two"}"#.utf8).write(to: file)
        _ = SessionNotebookStore(directory: folder)
        XCTAssertEqual(asideCopies().count, 2, "different content, another copy")
    }

    func test_a_file_missing_fields_is_read() throws {
        try makeFolder()
        try Data(#"{"version":1,"sessions":{"a":{"pinned":true},"b":{"nextStep":"x"},"c":{"done":true}}}"#.utf8).write(to: file)
        let store = SessionNotebookStore(directory: folder)
        XCTAssertFalse(store.isReadOnly)
        XCTAssertEqual(store.notebook.sessions, ["a": .init(pinned: true), "b": .init(nextStep: "x"), "c": .init(done: true)])
        XCTAssertEqual(store.notebook.projects, [:])
        XCTAssertEqual(asideCopies(), [])
    }

    func test_a_change_that_could_not_be_written_is_flagged() throws {
        let store = SessionNotebookStore(directory: folder)
        store.setNextStep("first", for: "k")
        XCTAssertFalse(store.lastSaveFailed)
        try chmod(folder, 0o500)
        store.setNextStep("second", for: "k")
        XCTAssertTrue(store.lastSaveFailed)
        XCTAssertEqual(store.note(for: "k").nextStep, "second", "kept in memory")
        try chmod(folder, 0o700)
        store.setPinned(true, for: "k")
        XCTAssertFalse(store.lastSaveFailed)
        try chmod(folder, 0o500)
        store.setPinned(false, for: "k")
        XCTAssertTrue(store.lastSaveFailed)
        try chmod(folder, 0o700)
        store.deleteAll()
        XCTAssertFalse(store.lastSaveFailed, "nothing is unsaved after a delete")
        store.setNextStep("second", for: "k")
        store.setPinned(true, for: "k")
        XCTAssertEqual(SessionNotebookStore(directory: folder).note(for: "k"), .init(nextStep: "second", pinned: true))
    }
}
#endif
