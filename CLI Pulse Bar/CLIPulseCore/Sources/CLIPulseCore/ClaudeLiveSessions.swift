#if os(macOS)
import Darwin
import Foundation

/// What running Claude Code processes say about their sessions (1.66).
///
/// Claude Code (desktop app and terminal alike) keeps a file per process,
/// `~/.claude/sessions/<pid>.json`, with the session it runs, its status
/// (`busy`, `idle`, `waiting` with `waitingFor`) and, in the desktop app, the
/// app's own id for the session (`hostSessionId`, `local_…`). It is the best
/// signal of whether a session is working, with two catches measured on
/// 2026-12-08:
///
/// * a file can outlive its process (a terminal session that ended at a
///   startup dialog left `waiting` behind), so a file counts only while a
///   process with its pid runs AND started at its `procStart`; a pid can be
///   reused;
/// * the desktop app keeps a process per open session for days, so a running
///   process says nothing about activity; `status` does.
///
/// Only `<digits>.json` files are opened, and only known keys are read. The
/// same folder holds `<pid>.<hash>.key` files, which are never touched.
struct ClaudeLiveSession: Equatable, Sendable {
    var pid: Int32
    /// When the process started, in whole seconds since 1970. With the pid it
    /// names one process.
    var start: Int
    var sessionId: String
    var cwd: String?
    var entrypoint: String?
    var kind: String?
    var hostSessionId: String?
    var name: String?
    var status: ClaudeLiveStatus

    /// Runs in somebody's terminal window. Not a background session
    /// (`claude --bg`), which waits on without a process.
    var isTerminal: Bool { entrypoint == "cli" && (kind ?? "interactive") == "interactive" }
}

enum ClaudeLiveSessions {
    /// The start time of a running process, in whole seconds since 1970; nil
    /// when no process has that pid. `sysctl` works in the App Sandbox
    /// (measured 2026-12-08), where `kill(pid, 0)` is denied.
    typealias ProcessStart = (Int32) -> Int?

    static let systemProcessStart: ProcessStart = { pid in
        process(pid).map { Int($0.kp_proc.p_un.__p_starttime.tv_sec) }
    }

    /// The name (16 characters at most) of the process that started this one,
    /// while it runs.
    static let systemParentName: @Sendable (Int32) -> String? = { pid in
        process(pid).flatMap { process($0.kp_eproc.e_ppid) }.map { parent in
            withUnsafeBytes(of: parent.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
    }

    /// CLI Pulse's helper, which runs the sessions started from the app: each
    /// tool is its direct child.
    static let helperName = "cli_pulse_helper"

    private static func process(_ pid: Int32) -> kinfo_proc? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else { return nil }
        return info
    }

    static func defaultFolder() -> URL {
        URL(fileURLWithPath: realUserHome())
            .appendingPathComponent(".claude", isDirectory: true)
            .appendingPathComponent("sessions", isDirectory: true)
    }

    /// The live sessions in `folder`, by Claude session id. Two running
    /// processes can name one session (it was opened again while the first
    /// still runs): one that asks for something or works comes first, then one
    /// with a menu open, then the rest; of two alike the one with the newer
    /// status.
    static func read(folder: URL = defaultFolder(), processStart: ProcessStart = systemProcessStart) -> [String: [ClaudeLiveSession]] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [:] }
        var out: [String: [ClaudeLiveSession]] = [:]
        // Sorted, so that the result never depends on the directory's order.
        for name in names.sorted() {
            guard name.hasSuffix(".json") else { continue }
            let stem = String(name.dropLast(".json".count))
            guard !stem.isEmpty, stem.allSatisfy(\.isASCIIDigit), let pid = Int32(stem) else { continue }
            let url = folder.appendingPathComponent(name, isDirectory: false)
            guard let data = try? Data(contentsOf: url, options: [.uncached]),
                  data.count < 64 * 1024,
                  let session = parse(data, pid: pid, processStart: processStart)
            else { continue }
            out[session.sessionId, default: []].append(session)
        }
        return out.mapValues { $0.sorted { (rank($0.status.status), $0.status.since) > (rank($1.status.status), $1.status.since) } }
    }

    private static func rank(_ status: ClaudeLiveStatus.Status) -> Int {
        switch status {
        case .waiting(let text): return SessionWaitReason(claudeWaitingFor: text) != nil ? 2 : 1
        case .busy: return 2
        case .idle, .other: return 0
        }
    }

    static func parse(_ data: Data, pid: Int32, processStart: ProcessStart) -> ClaudeLiveSession? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["pid"] as? NSNumber)?.int32Value == pid,
              let sessionId = SessionDigestText.field(object["sessionId"] as? String, max: SessionDigestText.idLimit),
              let text = object["procStart"] as? String,
              let running = processStart(pid),
              let procStart = procStartCandidates(text).first(where: { $0 == running })
        else { return nil }
        let since = (object["statusUpdatedAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
            ?? Date(timeIntervalSince1970: TimeInterval(procStart))
        let status: ClaudeLiveStatus.Status
        switch object["status"] as? String {
        case "busy": status = .busy
        case "idle", nil: status = .idle
        case "waiting":
            status = .waiting(for: (object["waitingFor"] as? String).flatMap {
                SessionDigestText.snippet($0, limit: SessionDigest.titleLimit)
            })
        case let other?: status = .other(SessionDigestText.snippet(other, limit: 40) ?? "")
        }
        let host = SessionDigestText.field(object["hostSessionId"] as? String, max: SessionDigestText.idLimit)
            .flatMap { $0.hasPrefix("local_") ? $0 : nil }
        return ClaudeLiveSession(
            pid: pid, start: procStart, sessionId: sessionId,
            cwd: SessionDigestText.field(object["cwd"] as? String, max: SessionDigestText.pathLimit),
            entrypoint: SessionDigestText.field(object["entrypoint"] as? String, max: SessionDigestText.idLimit),
            kind: SessionDigestText.field(object["kind"] as? String, max: SessionDigestText.idLimit),
            hostSessionId: host,
            name: (object["name"] as? String).flatMap { SessionDigestText.snippet($0, limit: SessionDigest.titleLimit) },
            status: ClaudeLiveStatus(status: status, since: since))
    }

    /// `procStart` is the process's start in C `ctime` form ("Mon Dec  7
    /// 17:10:26 2026"), in UTC as Claude Code 2.1.335 writes it; read in the
    /// Mac's own time zone as well, should a version write local time. Whole
    /// seconds since 1970.
    static func procStartCandidates(_ text: String) -> [Int] {
        let collapsed = text.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        return [TimeZone(identifier: "UTC"), TimeZone.current].compactMap { zone in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = zone
            formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
            return formatter.date(from: collapsed).map { Int($0.timeIntervalSince1970) }
        }
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
#endif
