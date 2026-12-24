#if os(macOS) && DEVID_BUILD
import Darwin
import Foundation
import os

/// One start of Antigravity's command-line tool (`AntigravityUsageReader`),
/// watched to its end. Developer ID build only.
///
/// Without a terminal: the tool can then not begin a sign-in, which would open
/// a browser. In a session, and so a process group, of its own from the moment
/// it runs, so that the programs it starts can be ended with it.
enum AntigravityUsageProcess {
    /// Its answer is about 2 KB.
    static let longestAnswer = 256 * 1024
    /// Between SIGTERM and SIGKILL.
    static let grace: TimeInterval = 2
    /// The same while the app quits, which waits for it.
    static let graceWhileQuitting: TimeInterval = 1

    private static let logger = Logger(subsystem: "com.clipulse", category: "AntigravityUsage")
    private static let lock = NSLock()
    /// The tool that runs, until it is reaped: its number is nobody else's.
    nonisolated(unsafe) private static var runningPID: pid_t?
    /// From `stopRunning` on nothing is started. Tests set it back.
    nonisolated(unsafe) static var isQuitting = false

    /// What the tool gets: nothing of the app's own environment but the
    /// language. The short `PATH` also keeps most MCP servers from starting
    /// (npx, uvx, docker); one set up with a full path still does.
    static func launchEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment, home: String = realUserHome()
    ) -> [String: String] {
        [
            "HOME": home,
            "USER": NSUserName(),
            "LOGNAME": NSUserName(),
            "TMPDIR": NSTemporaryDirectory(),
            "LANG": base["LANG"] ?? "en_US.UTF-8",
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            // No update for a start that only asks for the limits.
            "AGY_CLI_DISABLE_AUTO_UPDATE": "true",
        ]
    }

    /// An empty folder of its own: the tool takes the one it starts in as its
    /// workspace.
    static func workingDirectory() -> String {
        let directory = NSTemporaryDirectory() + "clipulse_antigravity_usage"
        try? FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return directory
    }

    /// What it printed. nil when it did not start, was ended after `limit`
    /// seconds, printed too much, or said by its exit code that it failed.
    /// `lookingEvery`: how often it is looked at; tests make that rare.
    static func run(
        _ tool: String, _ arguments: [String], limit: TimeInterval, lookingEvery interval: TimeInterval = 0.05
    ) async -> Data? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: runToItsEnd(tool, arguments, limit: limit, interval: interval))
            }
        }
    }

    /// The app is quitting, and the thread in `runToItsEnd` goes with it. So the
    /// tool and what it started are asked to end, and killed, before this
    /// returns: as soon as the tool has ended, and after `graceWhileQuitting`
    /// when it does not. launchd reaps them.
    ///
    /// The lock is held for one look at a time, so that thread can still reap;
    /// `runningPID` is nil then, and the number is not signalled again.
    static func stopRunning() {
        lock.withLock {
            isQuitting = true
            if let runningPID { _ = kill(-runningPID, SIGTERM) }
        }
        let asked = uptime()
        while true {
            let isOver = lock.withLock {
                guard let runningPID else { return true }
                guard hasEnded(runningPID) || uptime() - asked >= graceWhileQuitting else { return false }
                _ = kill(-runningPID, SIGKILL)
                return true
            }
            if isOver { return }
            usleep(20_000)
        }
    }

    private static func runToItsEnd(
        _ tool: String, _ arguments: [String], limit: TimeInterval, interval: TimeInterval
    ) -> Data? {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { return nil }
        defer { close(ends[0]) }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        _ = fcntl(ends[0], F_SETFL, O_NONBLOCK)
        let start = uptime()
        guard let pid = spawn(tool, arguments, output: ends[1]) else {
            close(ends[1])
            logger.notice("agy did not start")
            return nil
        }
        close(ends[1])

        var answer = Data()
        var ended = false
        while true {
            // Asked before the read: what it printed is in the pipe by then.
            ended = hasEnded(pid)
            answer.append(available(ends[0]))
            if ended || answer.count > longestAnswer || uptime() - start >= limit { break }
            usleep(useconds_t(interval * 1_000_000))
        }
        if !ended {
            _ = kill(-pid, SIGTERM)
            let asked = uptime()
            while !hasEnded(pid) {
                if uptime() - asked >= grace { _ = kill(-pid, SIGKILL) }
                usleep(50_000)
            }
        }
        // What it started and left behind goes too, while the unreaped process
        // still holds the group's number. It has ended: nothing here waits, so
        // the lock never holds up the app's end.
        var status: Int32 = 0
        lock.withLock {
            _ = kill(-pid, SIGTERM)
            _ = kill(-pid, SIGKILL)
            while waitpid(pid, &status, 0) == -1, errno == EINTR {}
            runningPID = nil
        }
        let seconds = uptime() - start
        logger.info("agy \(ended ? "ended" : "was stopped", privacy: .public) after \(seconds, format: .fixed(precision: 1), privacy: .public) s, status \(status, privacy: .public)")
        return ended && status == 0 && answer.count <= longestAnswer ? answer : nil
    }

    private static func spawn(_ tool: String, _ arguments: [String], output: Int32) -> pid_t? {
        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&fileActions, output, STDOUT_FILENO)
        posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addchdir_np(&fileActions, workingDirectory())

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Only the three descriptors above inherited; default signal handling
        // and an empty mask, whatever the app's (`ClaudeSignInRenewalProcess`).
        let flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
            | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attributes, Int16(flags))
        var allSignals: sigset_t = ~0
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        var noSignals: sigset_t = 0
        posix_spawnattr_setsigmask(&attributes, &noSignals)

        var argv: [UnsafeMutablePointer<CChar>?] = ([tool] + arguments).map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = launchEnvironment().map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        return lock.withLock {
            var pid: pid_t = 0
            guard !isQuitting else { return nil }
            guard posix_spawn(&pid, tool, &fileActions, &attributes, &argv, &envp) == 0, pid > 0 else { return nil }
            runningPID = pid
            return pid
        }
    }

    /// WNOWAIT: seen, not reaped.
    private static func hasEnded(_ pid: pid_t) -> Bool {
        var info = siginfo_t()
        return waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid == pid
    }

    private static func available(_ descriptor: Int32) -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while data.count <= longestAnswer {
            let count = read(descriptor, &buffer, buffer.count)
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }

    private static func uptime() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
}
#endif
