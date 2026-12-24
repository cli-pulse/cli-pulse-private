#if os(macOS)
import AppKit
import Foundation
import os

// 1.67: Antigravity's limits, read with Antigravity's own command.
//
// `agy usage --json` prints the limits of whoever is signed in to Antigravity
// on this Mac. Antigravity's tool uses, and renews, its own sign-in for that;
// CLI Pulse sees neither. But the command is a whole start of the tool, with
// the hooks and MCP servers set up in it. So it runs only when the user clicks
// "Read Antigravity's limits" on the Gemini card: never on a timer, at launch,
// on wake or with Refresh. What it answered is kept, and every refresh shows
// that (`GeminiCollector.collect`), with its date.
//
// Developer ID build only: an App Store app cannot start another app's
// program. The rest is compiled in both, so that both test runs cover it.

/// What is kept of the last reading, as JSON in the app's defaults:
/// percentages and dates, no account, sign-in or plan.
struct AntigravityReading: Codable, Equatable, Sendable {
    /// The last start of the tool, whatever came of it.
    var attemptedAt: Date?
    /// The last start gave no limits.
    var failed = false
    /// The last one that did, and its limits.
    var readAt: Date?
    var buckets: [GeminiCollector.AntigravityQuota.Bucket] = []

    /// For this long after a reading a click starts nothing: it is still good.
    static let keptFor: TimeInterval = 10 * 60

    /// Not once a limit has reset, which the card then no longer shows. A
    /// reading of the future was made before the clock was set back.
    func isRecent(at now: Date) -> Bool {
        guard let readAt, now >= readAt, now.timeIntervalSince(readAt) < Self.keptFor else { return false }
        return !buckets.contains { $0.resetTime.flatMap(sharedISO8601Parse).map { $0 <= now } ?? false }
    }

    /// The Gemini card made from the reading, without the limits that have
    /// reset since (`ProviderUsage.withoutPastLimits`); nil when none is left.
    /// A full limit has no reset time: it is over once its own window has
    /// passed, or it would be shown as full for good.
    func result(at now: Date) -> CollectorResult? {
        guard let readAt else { return nil }
        let left = buckets.filter { $0.resetTime != nil || now.timeIntervalSince(readAt) < $0.window.length }
        let all = GeminiCollector.buildAntigravityResult(.init(buckets: left))
        let usage = all.usage.withoutPastLimits(now: now)
        guard !usage.tiers.isEmpty else { return nil }
        return CollectorResult(usage: usage, dataKind: all.dataKind, readAt: readAt)
    }
}

extension GeminiCollector.AntigravityQuota {
    private static let ids: [String: (group: Group, window: Window)] = [
        "gemini-5h": (.gemini, .fiveHour),
        "gemini-weekly": (.gemini, .weekly),
        "3p-5h": (.claudeAndGPT, .fiveHour),
        "3p-weekly": (.claudeAndGPT, .weekly),
    ]

    /// What `agy usage --json` printed. A limit this version does not know is
    /// left out, and so is one without a fraction, which the tool leaves out
    /// when it does not know it. nil without a single limit.
    init?(agyUsage data: Data) {
        guard let answer = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let command = answer["command"] as? [String: Any], command["name"] as? String == "usage",
              let groups = (command["data"] as? [String: Any])?["groups"] as? [[String: Any]]
        else { return nil }
        let buckets: [Bucket] = groups.flatMap { $0["buckets"] as? [[String: Any]] ?? [] }.compactMap { bucket in
            guard let row = (bucket["id"] as? String).flatMap({ Self.ids[$0] }),
                  let fraction = bucket["remaining_fraction"] as? Double, fraction.isFinite else { return nil }
            return Bucket(
                group: row.group, window: row.window, remainingFraction: min(max(fraction, 0), 1),
                // Only what is a date is kept.
                resetTime: (bucket["reset_time"] as? String).flatMap { sharedISO8601Parse($0) == nil ? nil : $0 })
        }
        guard !buckets.isEmpty else { return nil }
        self.init(buckets: buckets)
    }
}

/// Why a click did not ask for the limits. Each has its sentence on the card.
/// The keychain dialog and the two locks can also come while the tool says its
/// version, so theirs do not say that nothing was started.
enum AntigravityReadObstacle: CaseIterable, Equatable, Sendable {
    /// Another process than the Developer ID app, one about to quit, or a Mac
    /// where the tool has not been used. The button is not there then.
    case notHere
    /// macOS is asking about a keychain item of CLI Pulse's: a second dialog,
    /// the tool's own, must not come on top.
    case keychainDialog
    case screenLocked
    /// The tool's sign-in is in the login keychain: macOS would ask for its
    /// password.
    case keychainLocked
    /// Gemini is switched off, or none of its accounts here uses this Mac's
    /// login.
    case noAccount
    /// By an earlier click, or by another copy of the app.
    case alreadyStarted
}

enum AntigravityReadAnswer: Equatable, Sendable {
    case read
    /// The tool was started, and gave no limits.
    case failed
    /// The last reading is still good (`AntigravityReading.isRecent`).
    case stillRecent
    case notStarted(AntigravityReadObstacle)
}

/// Starts `agy usage --json` for a click, and keeps what it answered. The main
/// app only.
public final class AntigravityUsageReader: @unchecked Sendable {
    public static let shared = AntigravityUsageReader()

    /// Everything the reading asks the system. Tests replace it.
    struct Environment: @unchecked Sendable {
        var now: () -> Date
        var isSandboxed: () -> Bool
        var antigravityIsUsed: () -> Bool
        /// Whether one of these entries is on and has this Mac's Gemini login.
        var hasTheLogin: ([ProviderConfig]) -> Bool
        var isKeychainDialogUp: () -> Bool
        /// nil when it cannot be told; treated as locked.
        var isScreenLocked: () -> Bool?
        var isKeychainUnlocked: () -> Bool
        /// Held while the tool runs, against a second copy of the app; nil when
        /// another holds it. Calling the returned closure releases it.
        var acquireInstanceLock: () -> (() -> Void)?
        var findTool: () -> String?
        /// What the tool printed; nil unless it ended well within `limit`.
        var run: (_ tool: String, _ arguments: [String], _ limit: TimeInterval) async -> Data?
        /// Ends a tool that is still running, before it returns.
        var stop: () -> Void
        var defaults: UserDefaults

        static var live: Environment {
            Environment(
                now: { Date() },
                isSandboxed: { MASSandboxGate.isSandboxed },
                antigravityIsUsed: { GeminiCollector.antigravityIsUsed() },
                hasTheLogin: { $0.contains { $0.isEnabled && GeminiCollector.mainApp.standsForAntigravity($0) } },
                isKeychainDialogUp: { KeychainInteraction.shared.isDialogUp },
                isScreenLocked: { ClaudeSignInRenewal.liveScreenLocked() },
                isKeychainUnlocked: { KeychainInteraction.loginKeychainIsUnlocked() },
                acquireInstanceLock: { ClaudeSignInRenewal.liveInstanceLock(named: "clipulse_antigravity_usage.lock") },
                findTool: {
                    toolPaths(home: realUserHome()).first { FileManager.default.isExecutableFile(atPath: $0) }
                },
                run: { tool, arguments, limit in
                    #if DEVID_BUILD
                    return await AntigravityUsageProcess.run(tool, arguments, limit: limit)
                    #else
                    return nil
                    #endif
                },
                stop: {
                    #if DEVID_BUILD
                    AntigravityUsageProcess.stopRunning()
                    #endif
                },
                defaults: .standard
            )
        }
    }

    // `cli_pulse_`: inside UnsandboxedDataMigration's allowlist of the app's
    // own standard-defaults keys.
    static let key = "cli_pulse_antigravity_limits"

    /// The first that leaves no empty conversation behind and never opens a
    /// terminal.
    static let oldestVersion = "1.6.2"
    static let versionLimit: TimeInterval = 5
    static let usageLimit: TimeInterval = 20

    static func toolPaths(home: String) -> [String] {
        ["/opt/homebrew/bin/agy", "/usr/local/bin/agy", home + "/.local/bin/agy"]
    }

    private static let logger = Logger(subsystem: "com.clipulse", category: "AntigravityUsage")

    private let environment: Environment
    private let lock = NSLock()
    private var enabled = false
    private var running = false
    private var onRead: (@Sendable (GeminiCollector.AntigravityQuota, Date) -> Void)?
    private var terminationObserver: NSObjectProtocol?

    init(environment: Environment = .live) {
        self.environment = environment
    }

    /// Whether this build can start the tool: the Developer ID build, and not
    /// sandboxed. Which of two texts is true depends on it too.
    public static var isOfferedInThisBuild: Bool {
        #if DEVID_BUILD
        return !MASSandboxGate.isSandboxed
        #else
        return false
        #endif
    }

    /// The app's launch: from now on a click may start the tool, where this
    /// build can and the runtime collects live. Starts nothing itself. Called
    /// unconditionally, so CI's App Store build compiles the call. Returns
    /// whether it turned it on.
    @discardableResult
    public static func enableForThisApp(allowsLiveCollection: Bool) -> Bool {
        guard allowsLiveCollection, isOfferedInThisBuild else { return false }
        shared.enableInThisProcess { quota, readAt in
            // New limits only, never the kept ones: Antigravity HUD dates them
            // by when it gets them.
            Task { await AntigravityHUDBridge.shared.quotaWasRead(quota, at: readAt) }
        }
        return true
    }

    func enableInThisProcess(onRead: @escaping @Sendable (GeminiCollector.AntigravityQuota, Date) -> Void) {
        lock.withLock {
            enabled = true
            self.onRead = onRead
            if terminationObserver == nil {
                terminationObserver = NotificationCenter.default.addObserver(
                    forName: NSApplication.willTerminateNotification, object: nil, queue: nil
                ) { [weak self] _ in self?.appWillTerminate() }
            }
        }
    }

    func appWillTerminate() {
        lock.withLock { enabled = false }
        environment.stop()
    }

    /// Whether a click may start the tool in this process.
    public var canRead: Bool { lock.withLock { enabled } }

    /// What was read last; nil in a process that reads nothing.
    var reading: AntigravityReading? {
        lock.withLock {
            guard enabled else { return nil }
            var kept = load()
            // `read` keeps a failure before the start, for a crash. While the
            // tool still runs it is none, and a refresh would show it.
            if running { kept.failed = false }
            return kept
        }
    }

    /// For the card's line under the limits.
    public var lastRead: Date? { reading?.readAt }
    public var lastTryFailed: Bool { reading?.failed ?? false }

    /// The click. `configs`: the Gemini entries of this Mac.
    func read(for configs: [ProviderConfig]) async -> AntigravityReadAnswer {
        let isFirst = lock.withLock {
            defer { running = true }
            return !running
        }
        guard isFirst else { return .notStarted(.alreadyStarted) }
        defer { lock.withLock { running = false } }

        if let obstacle = obstacle(for: configs) { return .notStarted(obstacle) }
        let before = load()
        if before.isRecent(at: environment.now()) { return .stillRecent }
        guard let releaseInstanceLock = environment.acquireInstanceLock() else { return .notStarted(.alreadyStarted) }
        defer { releaseInstanceLock() }

        // Kept before the start, as a failure, so that a crash leaves that.
        var reading = before
        reading.attemptedAt = environment.now()
        reading.failed = true
        save(reading)
        guard let tool = await newEnoughTool() else { return .failed }
        // Its version can take seconds, and the screen or the keychain can be
        // locked by then. That is no attempt either: what was kept stays.
        if let obstacle = obstacle(for: configs) {
            save(before)
            return .notStarted(obstacle)
        }
        guard let quota = await limits(from: tool) else { return .failed }
        let readAt = environment.now()
        reading.failed = false
        reading.readAt = readAt
        reading.buckets = quota.buckets
        save(reading)
        lock.withLock { onRead }?(quota, readAt)
        return .read
    }

    /// The first reason to start nothing. It is not an attempt: nothing is kept.
    private func obstacle(for configs: [ProviderConfig]) -> AntigravityReadObstacle? {
        let obstacle = firstObstacle(for: configs)
        if let obstacle {
            Self.logger.info("Antigravity's limits not read: \(String(describing: obstacle), privacy: .public)")
        }
        return obstacle
    }

    private func firstObstacle(for configs: [ProviderConfig]) -> AntigravityReadObstacle? {
        guard canRead, !environment.isSandboxed(), environment.antigravityIsUsed() else { return .notHere }
        if environment.isKeychainDialogUp() { return .keychainDialog }
        if environment.isScreenLocked() ?? true { return .screenLocked }
        if !environment.isKeychainUnlocked() { return .keychainLocked }
        return environment.hasTheLogin(configs) ? nil : .noAccount
    }

    /// Where the tool is, when its version is one to ask for the limits.
    private func newEnoughTool() async -> String? {
        guard let tool = environment.findTool() else {
            Self.logger.notice("Antigravity's limits: agy was not found")
            return nil
        }
        guard let version = await environment.run(tool, ["--version"], Self.versionLimit),
              Self.isNewEnough(String(decoding: version, as: UTF8.self)) else {
            Self.logger.notice("Antigravity's limits: agy is older than \(Self.oldestVersion, privacy: .public), or did not say")
            return nil
        }
        return tool
    }

    /// Logged without anything the tool printed: it can name the account.
    private func limits(from tool: String) async -> GeminiCollector.AntigravityQuota? {
        guard let answer = await environment.run(tool, ["usage", "--json"], Self.usageLimit) else { return nil }
        let quota = GeminiCollector.AntigravityQuota(agyUsage: answer)
        Self.logger.info("Antigravity's limits: \(quota?.buckets.count ?? 0, privacy: .public) read")
        return quota
    }

    static func isNewEnough(_ version: String) -> Bool {
        guard let number = version.range(of: #"\d+\.\d+\.\d+"#, options: .regularExpression) else { return false }
        return version[number].compare(oldestVersion, options: .numeric) != .orderedAscending
    }

    private func load() -> AntigravityReading {
        environment.defaults.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode(AntigravityReading.self, from: $0) } ?? AntigravityReading()
    }

    private func save(_ reading: AntigravityReading) {
        guard let data = try? JSONEncoder().encode(reading) else { return }
        environment.defaults.set(data, forKey: Self.key)
    }
}
#endif
