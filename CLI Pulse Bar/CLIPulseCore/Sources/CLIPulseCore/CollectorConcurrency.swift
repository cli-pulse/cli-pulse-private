// CollectorConcurrency — bounded fan-out + serialized error logging for the
// per-refresh collector run. Extracted from DataRefreshManager.runCollectors so
// the concurrency bound and the log-write serialization are unit-testable.
//
// Before this: runCollectors spawned an UNBOUNDED task per enabled provider
// (~48) every ~120s (+ helper-sync + manual refresh), and each failing
// collector opened the same error log with FileHandle.seekToEndOfFile()+write()
// concurrently — a thundering herd of subprocess/network work and an append race
// that interleaved/truncated log lines exactly when many collectors failed at
// once.

import Foundation

/// Upper bound on collectors running concurrently within a single refresh.
/// Tunable; 8 keeps refresh responsive without serializing the whole run.
let maxConcurrentCollectors = 8

/// Runs `work` over `items` with at most `maxConcurrent` tasks in flight at any
/// instant, returning the non-nil outputs (order not guaranteed). A new task is
/// started only as an in-flight one completes, so memory/subprocess pressure is
/// bounded regardless of how many items there are.
func mapWithConcurrencyLimit<Item: Sendable, Output: Sendable>(
    _ items: [Item],
    maxConcurrent: Int,
    _ work: @escaping @Sendable (Item) async -> Output?
) async -> [Output] {
    let limit = max(1, maxConcurrent)
    var results: [Output] = []
    await withTaskGroup(of: Output?.self) { group in
        var next = 0
        let seed = min(limit, items.count)
        while next < seed {
            let item = items[next]
            next += 1
            group.addTask { await work(item) }
        }
        while let out = await group.next() {
            if let out { results.append(out) }
            if next < items.count {
                let item = items[next]
                next += 1
                group.addTask { await work(item) }
            }
        }
    }
    return results
}

/// 1.64 (SEN-1): `task`'s value, or nil once `seconds` of awake time have passed.
///
/// Not a task group, which waits for every child (`LANPairingSession.withDeadline` says
/// why). The deadline is a GCD timer and the wait is on the main actor, so ending it
/// needs no cooperative-pool thread: a deadline that does could not fire with the pool
/// blocked (1.63.1, #781). DispatchTime does not count sleep, like `loadingSince`.
/// `task` is not cancelled here for running late; the caller decides. The caller's own
/// cancellation is passed on to `task`, and the caller still waits for its value or the
/// deadline, as it did when `task`'s work was its child.
///
/// The timer is a one-shot dispatch source, cancelled as soon as the value wins.
/// Cancelling a source releases its handler (and the wait it would resume) at once,
/// so a refresh that finishes in time leaves nothing behind for the rest of the
/// deadline; a work item given to `asyncAfter` stayed queued until then.
@MainActor
func waitForValue<T: Sendable>(of task: Task<T, Never>, atMost seconds: TimeInterval) async -> T? {
    await withTaskCancellationHandler {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let first = FirstClaim()
            let deadline = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            deadline.schedule(deadline: .now() + seconds)
            deadline.setEventHandler {
                // Fires once. Cancelling releases this handler, which holds
                // the source: nothing is kept after it.
                deadline.cancel()
                if first.claim() { continuation.resume(returning: nil) }
            }
            // Started before anything can cancel it: a source must not be
            // released before it is resumed.
            deadline.resume()
            Task {
                let value = await task.value
                if first.claim() {
                    deadline.cancel()
                    continuation.resume(returning: value)
                }
            }
        }
    } onCancel: {
        task.cancel()
    }
}

/// True for the first caller of `claim()` only: whichever of the value and the
/// deadline comes first resumes the wait.
private final class FirstClaim: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool { lock.withLock { defer { claimed = true }; return !claimed } }
}

/// Serializes appends to the collector error log. Many collectors failing at
/// once would otherwise each `seekToEndOfFile()`+`write()` the same file from
/// different threads, interleaving and truncating lines; funnelling every
/// append through one actor makes each line atomic with respect to the others.
actor CollectorErrorLog {
    /// Production sink (temp dir), matching the previous hard-coded path.
    static let shared = CollectorErrorLog(
        url: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("clipulse_collector_errors.log"))

    private let url: URL

    init(url: URL) { self.url = url }

    /// Append one already-formatted message line (a timestamp is prepended).
    func append(_ message: String) {
        let entry = "\(sharedISO8601Formatter.string(from: Date())) \(message)\n"
        guard let data = entry.data(using: .utf8) else { return }
        if let fh = try? FileHandle(forWritingTo: url) {
            defer { try? fh.close() }
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: data)
        } else {
            // File doesn't exist yet (or unwritable) — create it with this line.
            try? data.write(to: url, options: .atomic)
        }
    }
}
