#if os(macOS)
import Foundation

/// Orchestrates Claude usage data fetching across multiple source strategies.
///
/// App-runtime execution order (matches CodexBar `claude.md`):
/// 1. OAuth API (fastest, no async UI issues)
/// 2. CLI PTY probe (runs `claude /usage` in a pseudo-terminal)
/// 3. Web session (cookie-based, slowest, terminal fallback)
///
/// On success from any strategy, returns the result immediately.
/// On failure, logs the error and tries the next strategy.
/// If all strategies fail, throws the most actionable error.
public struct ClaudeSourceResolver: Sendable {

    /// Default strategy order: OAuth → CLI PTY → Web.
    /// Matches CodexBar's documented app-runtime preference.
    public static let defaultStrategies: [any ClaudeSourceStrategy] = [
        ClaudeOAuthStrategy(),
        ClaudeCLIPTYStrategy(),
        ClaudeWebStrategy(),
    ]

    private let strategies: [any ClaudeSourceStrategy]
    /// The last-known-good snapshot, read when every strategy failed.
    private let cachedSnapshot: @Sendable () -> ClaudeSnapshot?
    /// Keeps a strategy's figures as that last-known-good snapshot.
    private let saveSnapshot: @Sendable (ClaudeSnapshot) -> Void

    public init(strategies: [any ClaudeSourceStrategy]? = nil) {
        self.init(strategies: strategies, cachedSnapshot: { Self.readCachedSnapshot() })
    }

    /// Tests pass their own cache, so a snapshot this Mac's helper wrote in
    /// the last 24 hours never decides what a failing chain throws. One whose
    /// strategies succeed passes its own `saveSnapshot` too: the default
    /// writes this Mac's real file.
    init(
        strategies: [any ClaudeSourceStrategy]?,
        cachedSnapshot: @escaping @Sendable () -> ClaudeSnapshot?,
        saveSnapshot: @escaping @Sendable (ClaudeSnapshot) -> Void = { ClaudeSourceResolver.cacheSnapshot($0) }
    ) {
        self.strategies = strategies ?? Self.defaultStrategies
        self.cachedSnapshot = cachedSnapshot
        self.saveSnapshot = saveSnapshot
    }

    /// Resolve Claude usage using the configured strategy chain.
    ///
    /// Respects `config.sourceMode`:
    /// - `.auto`: tries all available strategies in order
    /// - `.oauth` / `.web` / `.cli`: uses only that specific strategy
    /// - Other modes: falls through to auto behavior
    public func resolve(config: ProviderConfig) async throws -> CollectorResult {
        do {
            return try await resolveKeepingFailures(config: config)
        } catch let exhausted as ClaudeStrategiesExhausted {
            throw exhausted.primary
        }
    }

    /// `resolve`, except that when every strategy in the chain failed (and the
    /// snapshot cache had nothing) it throws `ClaudeStrategiesExhausted` with
    /// each failure, not only the one `resolve` throws. `ClaudeCollector` uses
    /// it to tell a refused Claude Code login from a failure of its own.
    func resolveKeepingFailures(config: ProviderConfig) async throws -> CollectorResult {
        Self.log("resolve start, sourceMode=\(config.sourceMode), helper=\(ClaudeHelperContract.diagnosticSummary())")

        let rawSnapshot: ClaudeSnapshot

        switch config.sourceMode {
        case .oauth:
            rawSnapshot = try await runSingle(ClaudeOAuthStrategy(), config: config, label: "oauth-explicit")
        case .web:
            rawSnapshot = try await runSingle(ClaudeWebStrategy(), config: config, label: "web-explicit")
        case .cli:
            rawSnapshot = try await runSingle(ClaudeCLIPTYStrategy(), config: config, label: "cli-explicit")
        default:
            rawSnapshot = try await runChain(config: config)
        }

        // Persist any account metadata we observed so a later quota-only
        // failure can still surface "Signed in as X" under diagnostic copy.
        Self.persistAccountInfoIfPresent(
            from: rawSnapshot,
            config: config
        )

        // Merge the persisted account cache into the snapshot only when the
        // snapshot belongs to the one machine-global compatibility account.
        // Usage fields are not touched — pure metadata merge.
        let accountInfo =
            config.sharedCredentialFallbackDisabled != true
                && ProviderSharedCredentialOwner.isOwner(
                    kind: .claude,
                    accountID: config.accountID
                )
            ? ClaudeHelperContract.readAccountInfo()
            : nil
        let snapshot = rawSnapshot.mergingAccountInfo(accountInfo)

        let result = ClaudeResultBuilder.build(from: snapshot)
        Self.logResult(result, source: snapshot.sourceLabel)
        return result
    }

    /// Cache any account metadata present on the incoming snapshot to the
    /// sibling `claude_account.json` file. No-op when all account fields are nil.
    private static func persistAccountInfoIfPresent(
        from snapshot: ClaudeSnapshot,
        config: ProviderConfig
    ) {
        guard
            config.sharedCredentialFallbackDisabled != true,
            ProviderSharedCredentialOwner.isOwner(
                kind: .claude,
                accountID: config.accountID
            )
        else {
            return
        }
        let info = ClaudeAccountInfo(
            accountEmail: snapshot.accountEmail,
            rateLimitTier: snapshot.rateLimitTier,
            weeklyReset: snapshot.weeklyReset
        )
        guard !info.isEmpty else { return }
        do {
            try ClaudeHelperContract.writeAccountInfo(info)
            log("[account-cache] wrote account info to \(ClaudeHelperContract.accountInfoPath)")
        } catch {
            log("[account-cache] write failed: \(error.localizedDescription)")
        }
    }

    /// Whether any strategy is available for the given config.
    public func isAvailable(config: ProviderConfig) -> Bool {
        strategies.contains { $0.isAvailable(config: config) }
    }

    // MARK: - Internal

    private func runSingle(_ strategy: any ClaudeSourceStrategy, config: ProviderConfig, label: String) async throws -> ClaudeSnapshot {
        return try await strategy.fetch(config: config)
    }

    private func runChain(config: ProviderConfig) async throws -> ClaudeSnapshot {
        var errors: [ClaudeStrategyFailure] = []

        for strategy in strategies {
            guard strategy.isAvailable(config: config) else {
                Self.log("[\(strategy.sourceLabel)] skipped: not available")
                continue
            }

            do {
                Self.log("[\(strategy.sourceLabel)] attempting...")
                let snapshot = try await strategy.fetch(config: config)
                Self.log("[\(strategy.sourceLabel)] success")
                // Cache successful result to snapshot file so subsequent
                // 429/401 failures can fall back to the cached data. Not what
                // was read from that file: saving stamps it with the current
                // time, so with a refresh every few minutes the same figures
                // stayed new for ever and the failure was never shown.
                if snapshot.sourceLabel != ClaudeWebStrategy.helperSnapshotLabel {
                    saveSnapshot(snapshot)
                }
                return snapshot
            } catch {
                let shouldFallback: Bool
                if let stratError = error as? ClaudeStrategyError {
                    shouldFallback = stratError.shouldFallback
                } else {
                    shouldFallback = true
                }

                errors.append(ClaudeStrategyFailure(
                    source: strategy.sourceLabel, sourceType: strategy.sourceType, error: error))
                Self.log("[\(strategy.sourceLabel)] failed: \(error.localizedDescription), fallback=\(shouldFallback)")

                if !shouldFallback {
                    throw error
                }
            }
        }

        // All live strategies exhausted — try the snapshot cache as last resort.
        // The cache accepts last-known-good snapshots much longer than the
        // WebStrategy live window, bridging transient 429 rate-limit windows.
        Self.log("[cache] attempting fallback, paths=\(ClaudeHelperContract.snapshotCandidatePaths.joined(separator: ", "))")
        if let cached = cachedSnapshot() {
            return cached
        }

        // Truly no data available — log and throw
        if !errors.isEmpty {
            // 1.59: DEBUG builds only, like the resolver log below. A
            // release build wrote this into `$TMPDIR` for every user, with
            // file paths and error text nobody read.
            #if DEBUG
            let logPath = NSTemporaryDirectory() + "clipulse_claude_fallback.log"
            let timestamp = sharedISO8601Formatter.string(from: Date())
            var msg = "[\(timestamp)] All Claude strategies failed (including cache):\n"
            for failure in errors {
                msg += "  - \(failure.source): \(failure.error.localizedDescription)\n"
            }
            msg += "  - cache: \(ClaudeHelperContract.snapshotCandidatePaths.joined(separator: ", ")) — see resolver log for details\n"
            if let fh = FileHandle(forWritingAtPath: logPath) {
                fh.seekToEndOfFile()
                fh.write(msg.data(using: .utf8) ?? Data())
                fh.closeFile()
            } else {
                try? msg.write(toFile: logPath, atomically: true, encoding: .utf8)
            }
            #endif

            throw ClaudeStrategiesExhausted(failures: errors)
        }

        throw ClaudeStrategyError.noToken
    }

    // MARK: - Snapshot cache (single source of truth: ClaudeHelperContract.snapshotPath)

    /// Max age for cache fallback. WebStrategy stays strict (10 min), but the
    /// resolver can continue serving the last-known-good bars for much longer.
    private static let cacheMaxAge: TimeInterval = ClaudeHelperContract.cacheSnapshotAge

    /// Cache a successful snapshot to disk for fallback during rate-limit windows.
    private static func cacheSnapshot(_ snapshot: ClaudeSnapshot) {
        do {
            try ClaudeHelperContract.writeSnapshot(snapshot)
            log("[cache] wrote snapshot to \(ClaudeHelperContract.snapshotPath)")
        } catch {
            log("[cache] WRITE FAILED: \(error.localizedDescription)")
        }
    }

    /// Read a cached snapshot with full diagnostics.
    /// Accepts snapshots up to `cacheMaxAge` old.
    private static func readCachedSnapshot() -> ClaudeSnapshot? {
        for path in ClaudeHelperContract.snapshotCandidatePaths {
            let exists = FileManager.default.fileExists(atPath: path)
            guard exists else {
                log("[cache] path=\(path) exists=false")
                continue
            }

            guard let data = FileManager.default.contents(atPath: path) else {
                log("[cache] path=\(path) exists=true BUT contents()=nil (permissions?)")
                continue
            }

            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                log("[cache] path=\(path) exists=true size=\(data.count) BUT JSON parse failed")
                continue
            }

            let fetchedAtStr = json["fetched_at"] as? String ?? "missing"
            // v1.50: tolerant parse. Strict returned nil for the app-group
            // helper's microsecond format, so this diagnostic reported every
            // such snapshot as infinitely old while `readSnapshot` was treating
            // the same file as fresh. `.infinity` stays the right answer for a
            // genuinely unparseable value; the two now agree on which values
            // those are.
            let date = sharedISO8601Parse(fetchedAtStr)
            let age = date.map { Date().timeIntervalSince($0) } ?? .infinity
            let liveFresh = age <= ClaudeHelperContract.maxSnapshotAge
            let cacheFresh = age <= cacheMaxAge

            log("[cache] path=\(path) exists=true age=\(Int(age))s liveFresh=\(liveFresh) cacheFresh=\(cacheFresh) fetched_at=\(fetchedAtStr)")

            guard cacheFresh else {
                log("[cache] REJECTED path=\(path): age \(Int(age))s > cacheMaxAge \(Int(cacheMaxAge))s")
                continue
            }

            guard let snapshot = ClaudeHelperContract.readSnapshot(
                maxAge: cacheMaxAge,
                sourceLabel: "cache"
            ) else {
                log("[cache] REJECTED path=\(path): helper contract could not parse accepted snapshot")
                continue
            }

            let tierSummary = [
                snapshot.sessionUsed.map { "session=\($0)" },
                snapshot.weeklyUsed.map { "weekly=\($0)" },
                snapshot.sonnetUsed.map { "sonnet=\($0)" },
            ].compactMap { $0 }.joined(separator: " ")
            log("[cache] ACCEPTED path=\(path): source=\(json["source"] ?? "?") \(tierSummary) tier=\(snapshot.rateLimitTier ?? "?")")
            return snapshot
        }

        return nil
    }

    /// The resolver's trace: the console and `$TMPDIR/clipulse_claude_resolver.log`,
    /// in DEBUG builds only.
    ///
    /// 1.59: release builds wrote the file too, for every user, with
    /// snapshot and account-cache paths in it ("wrote snapshot to <path>").
    /// The message is an autoclosure so a release build does not even build
    /// it: some lines read the helper files to describe them.
    private static func log(_ message: @autoclosure () -> String) {
        #if DEBUG
        let text = message()
        print("[ClaudeSourceResolver] \(text)")
        appendToLog(text)
        #endif
    }

    /// Log the final CollectorResult with all fields needed for runtime verification.
    private static func logResult(_ result: CollectorResult, source: String) {
        #if DEBUG
        let u = result.usage
        let tierNames = u.tiers.map { "\($0.name)(\($0.remaining)/\($0.quota))" }.joined(separator: ", ")
        log("SUCCESS source=\(source) provider=\(u.provider) quota=\(u.quota ?? 0) remaining=\(u.remaining ?? 0) tiers.count=\(u.tiers.count) tiers=[\(tierNames)] plan_type=\(u.plan_type ?? "nil") reset_time=\(u.reset_time ?? "nil")")
        #endif
    }

    #if DEBUG
    private static func appendToLog(_ message: String) {
        let logPath = NSTemporaryDirectory() + "clipulse_claude_resolver.log"
        let timestamp = sharedISO8601Formatter.string(from: Date())
        let entry = "[\(timestamp)] \(message)\n"
        if let fh = FileHandle(forWritingAtPath: logPath) {
            fh.seekToEndOfFile()
            fh.write(entry.data(using: .utf8) ?? Data())
            fh.closeFile()
        } else {
            try? entry.write(toFile: logPath, atomically: true, encoding: .utf8)
        }
    }
    #endif
}
/// One strategy's failure in a resolver run.
struct ClaudeStrategyFailure: Sendable {
    let source: String
    let sourceType: SourceType
    let error: Error
}

/// Every strategy in the chain failed and the snapshot cache had nothing.
/// Thrown by `ClaudeSourceResolver.resolveKeepingFailures`; `resolve` throws
/// `primary` in its place.
struct ClaudeStrategiesExhausted: Error, Sendable {
    let failures: [ClaudeStrategyFailure]

    /// The most actionable failure, as the resolver's doc comment always
    /// promised (it threw the last one until 1.63.3): the first a credential
    /// was refused for (`.auth`), else the first the provider answered with an
    /// error status (`.http`), else the last. A refused OAuth token used to be
    /// replaced by whatever the CLI probe or the web strategy failed with next.
    var primary: Error {
        let categories = failures.map { CollectorFailureCategory.categorize($0.error) }
        if let auth = categories.firstIndex(of: .auth) { return failures[auth].error }
        if let http = categories.firstIndex(of: .http) { return failures[http].error }
        return failures.last?.error ?? ClaudeStrategyError.noToken
    }
}
#endif
