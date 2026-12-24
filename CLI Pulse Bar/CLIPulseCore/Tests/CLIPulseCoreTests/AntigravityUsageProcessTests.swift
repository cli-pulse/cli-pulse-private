#if os(macOS) && DEVID_BUILD
import Darwin
import XCTest
@testable import CLIPulseCore

/// 1.67: one start of Antigravity's command-line tool, with invented scripts
/// in a temporary folder in its place.
final class AntigravityUsageProcessTests: XCTestCase {

    private var folder = ""

    override func setUpWithError() throws {
        try super.setUpWithError()
        folder = NSTemporaryDirectory() + "agy-tests-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        addTeardownBlock { [folder] in try? FileManager.default.removeItem(atPath: folder) }
    }

    /// A stand-in for the tool. `$folder` is the test's own.
    private func tool(_ script: String) throws -> String {
        let path = folder + "/agy"
        try "#!/bin/sh\nfolder='\(folder)'\n\(script)\n".write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        return path
    }

    /// The process a script wrote down as `name`.
    private func pid(_ name: String) throws -> pid_t {
        let text = try String(contentsOfFile: folder + "/" + name, encoding: .utf8)
        return try XCTUnwrap(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    /// A child without its parent is launchd's to reap: that takes a moment.
    private func isGone(_ pid: pid_t) -> Bool {
        for _ in 0..<100 {
            if kill(pid, 0) == -1, errno == ESRCH { return true }
            usleep(20_000)
        }
        kill(pid, SIGKILL)
        return false
    }

    func testTheLaunchEnvironmentIsBuiltFromNothing() async throws {
        let ours = ["LANG": "ja_JP.UTF-8", "ANTHROPIC_API_KEY": "invented", "PATH": "/opt/homebrew/bin", "HOME": "/elsewhere"]
        XCTAssertEqual(AntigravityUsageProcess.launchEnvironment(base: ours, home: "/Users/someone"), [
            "HOME": "/Users/someone", "USER": NSUserName(), "LOGNAME": NSUserName(),
            "TMPDIR": NSTemporaryDirectory(), "LANG": "ja_JP.UTF-8",
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "AGY_CLI_DISABLE_AUTO_UPDATE": "true",
        ])

        // And it is what the tool gets.
        setenv("CLIPULSE_TEST_ONLY", "invented", 1)
        defer { unsetenv("CLIPULSE_TEST_ONLY") }
        let printed = await AntigravityUsageProcess.run(try tool("/usr/bin/env"), [], limit: 10)
        let names = String(decoding: try XCTUnwrap(printed), as: UTF8.self).split(separator: "\n")
            .map { $0.prefix { $0 != "=" } }.map(String.init)
        // The shell adds these three itself.
        XCTAssertEqual(Set(names).subtracting(["PWD", "SHLVL", "_"]),
                       Set(AntigravityUsageProcess.launchEnvironment().keys))
    }

    /// No terminal to begin a sign-in in, an empty folder as its workspace, and
    /// a session of its own.
    func testHowTheToolIsStarted() async throws {
        let printed = await AntigravityUsageProcess.run(try tool("""
            echo "$1 $2"
            [ -t 0 ] || [ -t 1 ] || [ -t 2 ] || echo "no terminal"
            cat | wc -c | tr -d ' '
            pwd -P
            ls -A | wc -l | tr -d ' '
            [ "$(ps -o pgid= -p $$ | tr -d ' ')" = $$ ] && echo "own group"
            echo "a word for nobody" >&2
            """), ["usage", "--json"], limit: 10)
        let lines = String(decoding: try XCTUnwrap(printed), as: UTF8.self).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 6, "\(lines)")
        XCTAssertEqual(lines.first, "usage --json")
        XCTAssertEqual(lines[1], "no terminal")
        XCTAssertEqual(lines[2], "0", "it had something to read")
        XCTAssertTrue(lines[3].hasSuffix("/clipulse_antigravity_usage"), lines[3])
        XCTAssertEqual(lines[4], "0", "its folder is not empty")
        XCTAssertEqual(lines[5], "own group")
        let mode = try FileManager.default.attributesOfItem(
            atPath: AntigravityUsageProcess.workingDirectory())[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o700)
    }

    func testAFailedOrEndlessAnswerIsNone() async throws {
        let limits = await AntigravityUsageProcess.run(try tool("echo limits"), [], limit: 10)
        XCTAssertEqual(limits, Data("limits\n".utf8))
        let failed = await AntigravityUsageProcess.run(try tool("echo limits; exit 3"), [], limit: 10)
        XCTAssertNil(failed)
        let endless = await AntigravityUsageProcess.run(try tool("echo $$ > $folder/tool; exec yes"), [], limit: 10)
        XCTAssertNil(endless)
        XCTAssertTrue(isGone(try pid("tool")))
        let missing = await AntigravityUsageProcess.run(folder + "/nothing", [], limit: 10)
        XCTAssertNil(missing)
        // More than a pipe holds, and less than is too much.
        let long = await AntigravityUsageProcess.run(
            try tool("head -c 200000 /dev/zero"), [], limit: 10)
        XCTAssertEqual(long?.count, 200_000)
    }

    /// An MCP server or a hook the tool started goes with it.
    func testAHungAgyIsStoppedWithItsChildren() async throws {
        let start = Date()
        let answer = await AntigravityUsageProcess.run(try tool("""
            echo $$ > $folder/tool
            sleep 300 &
            echo $! > $folder/child
            echo limits
            wait
            """), [], limit: 1)
        XCTAssertNil(answer, "half an answer")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 1)
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
        XCTAssertTrue(isGone(try pid("tool")))
        XCTAssertTrue(isGone(try pid("child")), "what the tool started is still running")
    }

    /// Neither listens to a polite end.
    func testADeafAgyIsKilledWithItsChildren() async throws {
        let answer = await AntigravityUsageProcess.run(try tool("""
            trap '' TERM
            echo $$ > $folder/tool
            sleep 300 &
            echo $! > $folder/child
            while :; do sleep 1; done
            """), [], limit: 1)
        XCTAssertNil(answer)
        XCTAssertTrue(isGone(try pid("tool")))
        XCTAssertTrue(isGone(try pid("child")))
    }

    /// The tool ends well and leaves something running. Its answer counts, and
    /// is not waited for though the child holds the pipe open.
    func testWhatAFinishedAgyLeavesBehindIsStopped() async throws {
        let start = Date()
        let answer = await AntigravityUsageProcess.run(try tool("""
            sleep 300 &
            echo $! > $folder/child
            echo limits
            """), [], limit: 10)
        XCTAssertEqual(answer, Data("limits\n".utf8))
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        XCTAssertTrue(isGone(try pid("child")))
    }

    /// The app quits while the tool runs.
    func testQuittingEndsTheToolAndItsChildren() async throws {
        let tool = try tool("""
            sleep 300 &
            echo $! > $folder/child
            echo $$ > $folder/tool
            wait
            """)
        async let answer = AntigravityUsageProcess.run(tool, [], limit: 60)
        for _ in 0..<500 where (try? pid("tool")) == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        let (parent, child) = (try pid("tool"), try pid("child"))
        AntigravityUsageProcess.stopRunning()
        let ended = await answer
        XCTAssertNil(ended)
        XCTAssertTrue(isGone(parent))
        XCTAssertTrue(isGone(child))
        AntigravityUsageProcess.stopRunning()
    }
}
#endif
