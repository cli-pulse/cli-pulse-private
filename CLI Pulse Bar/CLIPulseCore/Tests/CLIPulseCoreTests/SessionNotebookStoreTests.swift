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
        try? FileManager.default.removeItem(at: folder)
    }

    private func names() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    func test_notes_are_kept_privately_for_the_next_launch() throws {
        let store = SessionNotebookStore(directory: folder)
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
        try Data("{\"version\":1,\"sess".utf8).write(to: folder.appendingPathComponent(".\(SessionNotebookStore.fileName).dead"))
        XCTAssertEqual(SessionNotebookStore(directory: folder).note(for: "k").nextStep, "kept")
    }

    func test_delete_all_removes_the_file() {
        let store = SessionNotebookStore(directory: folder)
        store.setNextStep("gone soon", for: "k")
        store.setProjectNote("gone soon", for: "p")
        store.deleteAll()
        XCTAssertEqual(store.notebook, SessionNotebook())
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(SessionNotebookStore(directory: folder).notebook, SessionNotebook())
    }
}
#endif
