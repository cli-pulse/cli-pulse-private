#if os(macOS)
import Foundation

// MARK: - Cache Types

/// Cache-rules version for the Claude cache (and for any provider without its
/// own version below). Bump it when a change to `CostUsageScanner` or
/// `ClaudePricingTable` would make numbers already stored in `claude-v2.json`
/// wrong: a Claude pricing row added, removed or repriced, a dated rate, a
/// change to which row a model name resolves to, or a change to how Claude
/// lines are counted.
///
/// Why: per-event cost is computed inside `parseClaudeFile` and stored as
/// `costNanos` in the per-day-model bucket. The `entriesFromClaudeCache`
/// reconstruction has a fallback that prices the bucket's token sum
/// (`Pricing.claudeAggregateCostUSD`) when its summed `costNanos` is exactly
/// zero — but that fallback gives the
/// WRONG answer once even one new event lands in a previously-zero bucket: the
/// bucket then has partial cost, the fallback is skipped, and only the new
/// events' contribution is reported.
///
/// A bump invalidates that provider's saved cache on the next `load()`
/// (returns an empty cache), forcing the next scan to re-parse every JSONL file
/// of THAT provider with the current rules. The versions are per provider
/// because the costs are: the Claude logs on a busy machine are thousands of
/// files and gigabytes, the Codex logs a hundred-odd files, and a Codex change
/// has no reason to make anyone re-read their Claude history.
///
/// History (one shared number until 1.56, so entries 1–4 apply to both caches):
///   1 — initial schema (no version field on disk; default Int = 0
///       on legacy files made them count as "stale" against this
///       constant, which is the desired behaviour).
///   2 — May 2026: `claude-opus-4-7` priced + family-fallback added
///       (PR fix-claude-usage-cost-accuracy). Caches written with
///       pricingVersion=0 had `costNanos=0` for every Opus 4.7
///       event; bump invalidates them so a normal refresh — not a
///       manual Force Rescan — produces correct Today/Week cost.
///   3 — Jul 2026: `claude-opus-4-8` priced with a dedicated entry.
///       Before this, the family fallback relabeled every opus-4-8
///       event `opus-4-7`, so the By-Model breakdown mis-attributed
///       ~all current Claude Code traffic. The stored per-file model
///       key is the normalized name, so a bump is required to re-parse
///       existing logs under the correct `opus-4-8` label.
///   4 — Aug 2026: the Claude 5 generation priced, and the pricing key
///       split away from the display name. Every cache written before
///       this holds `costNanos=0` for every `claude-opus-5`,
///       `claude-fable-5`, `claude-sonnet-5`, `gpt-5.6-sol` and
///       `gpt-5.6-terra` event — 15.47 billion tokens at zero on the
///       machine this was found on, every day since 2026-07-30. Same
///       failure as bump 2, one generation later: the family fallback
///       required a four-component `claude-opus-4-8` shape and the
///       generation bump dropped the fourth component. Without this
///       bump the fix would only apply to logs written from here on,
///       and every historical day would keep reading $0.
///   5 — not used for Claude. It is the Codex cache's first version of its
///       own (`costUsageCodexCacheRulesVersion`); skipping it keeps every
///       number naming one set of rules.
///   6 — 1.56: Claude responses are counted once, from their last line (it
///       was the first line, which undercounts output: a response's output
///       count grows line by line), including lines read by a later scan and
///       lines a log repeats further down; a response without a `requestId`
///       is identified by its session and message id; a proxy's preliminary
///       estimate is not billed. See `CostUsageAccountingRules` and
///       `CostUsageClaudeLogState`. A cache written under 4 holds responses
///       counted from their first line, some of them more than once.
///   7 — 1.56: Claude prices from `ClaudePricingTable`, Anthropic's page on
///       2026-10-03. Rows for Opus 5.5, Fable 5.1, Sonnet 5.5 and Mythos 5 /
///       5.1 (Opus 5.5 and Fable 5.1 had borrowed Opus 5's and Fable 5's
///       cache-hit rates, 2.5x and 4x theirs); Sonnet 5 at $2 / $10, not
///       $3 / $15; 1-hour cache writes at 2x input instead of 1.25x; the
///       200K tier charged on the whole request when its prompt is over 200K
///       (it was split per token kind at 200K each), and for Opus 4.6 and
///       Sonnet 4.6 only before 2026-03-13. A cache written under 6 holds
///       costs at the old table. `ClaudePricingTableTests.
///       test_claude_rate_changes_come_with_a_rules_version_bump` pins a
///       fingerprint of the table next to this number.
///   8 — not used for Claude. It is the Codex cache's (1.56, P0-1b).
///   9 — not used for Claude. It is the Codex cache's (1.59.1, N1).
///  10 — not used for Claude. It is the Codex cache's (1.60, A4/A5).
///  11 — 1.67: Anthropic's prices on 2026-12-23. Rows for Fable 5.2 and
///       Mythos 5.2, Opus 5.6, Sonnet 5.6 and Haiku 5.5, which had borrowed an
///       older model's rate (Haiku 5.5 ten times its own input price), with
///       Haiku 5.5's step at a prompt of 100,000 tokens; Sonnet 5.5's cache
///       hits at $0.10 from 2026-10-07 (it was $0.20 throughout); and a
///       response in Fast mode (`usage.speed`) at the Fast price
///       (`ClaudePricingTable.fastMultipliers`), not the standard one. A cache
///       written under 7 holds costs at the old table.
///  12 — not used for Claude. It is the Codex cache's (1.67).
///  13 — 1.67: a Claude response found in several logs counts in one. Branching
///       a conversation copies its lines into the new log, and a subagent's log
///       can start with its parent's; each copy used to count again, in tokens,
///       cost and messages. The first log that counts a response keeps it, the
///       oldest file on a first read, and the others skip its lines
///       (`CostUsageFileUsage.responses` and `copiesFrom`). A cache written
///       under 11 counts every copy, and does not say which log owns what.
///  14 — not used for Claude. It is the Codex cache's (1.68).
let costUsageCachePricingVersion: Int = 13

/// Cache-rules version for the Codex cache (`codex-v2.json`). Bump it when
/// `CodexPricingTable` changes (a row added, removed or repriced, a dated rate,
/// an alias), when `normalizeCodexModel` or `codexPriceResolution` changes what
/// a model is stored under or which row it is billed at, or when the rules that
/// decide which Codex tokens count change. Only the Codex logs are re-read.
///
/// Each Codex request is priced when it is read and its cost stored in slot 3
/// of the day × model row, so cached days keep the price they were read at
/// until this is bumped. `CodexTokenAccountingTests.
/// test_codex_rate_changes_come_with_a_rules_version_bump` pins a fingerprint
/// of the table and of how a fixed list of names resolves next to this number,
/// so a pricing change without the bump fails the build.
///
/// History (1–4: see `costUsageCachePricingVersion`):
///   5 — 1.56: Codex accounting rules. Every rollout file counts on its own
///       (a subagent's file is no longer dropped for sharing its parent's
///       `session_id`); files that share a `payload.id` are copies only when
///       one's events lie within the other's time span; the cumulative
///       counter's baseline only rises; a subagent or fork does not count
///       history copied from its parent (lines before its
///       `subagent_history_start_ordinal` once an ancestor's session_meta is
///       copied in ahead of them, or, in a migrated rollout with no such
///       session_meta, the parent's replayed tail before the first
///       inter-agent message), and no file counts a counter carried over from
///       before its first event; and each request is priced when it is read,
///       at the `CodexPricingTable` rate in force at its own time, into slot 3
///       of the day × model row. A cache written under 4 holds token-only rows
///       counted by the old rules. (Changed before 1.56 shipped, so still 5.)
///   6, 7 — not used for Codex. They are the Claude cache's (1.56: #624's
///       counting, and the price table of #647); skipping them keeps every
///       number naming one set of rules.
///   8 — 1.56 (P0-1b): two of CodexBar's subagent and fork rules. A
///       subagent rollout without a history ordinal is classified whole
///       (`CodexSubagentRolloutShape`): its own history starts at a turn its
///       parent's message triggers, after copied history or confirmed by its
///       first own event, or at an opening total with no request of its own,
///       and the events before it are not counted. Until a child with a
///       history ordinal counts its first tokens, a repeat of the counter it
///       started from or a copied snapshot adds nothing. A cache written under
///       5 can hold copied history counted as usage.
///   9 — 1.59.1 (N1): the sessions Codex archives as `*.jsonl.zst` are read
///       (`LogByteReader`, `CostUsageScanner.codexLogs(in:)`). Nothing about
///       how a file is counted changed, and an entry written under 8 is still
///       right for its file; the bump is for the history. The Codex history
///       rebuild (`CodexHistoryRebuild`) runs once per version, and under 8
///       it read only `.jsonl`: a day older than the routine month whose
///       sessions were partly archived by then took the figure of the part
///       still in `.jsonl` (a day with none left kept its old figure). The
///       bump makes it read those days again, archives included.
///  10 — 1.60 (A4, A5): a turn on the Fast (priority) tier is priced at the
///       Fast rate (`CodexPricingTable.fastMultipliers`), from the setting the
///       rollout records (`thread_settings_applied`), carried across
///       incremental reads in `CostUsageCodexFileState`; and a
///       `codex-auto-review` request from 2026-10-06 in a session created
///       signed in with ChatGPT is priced at $0 instead of having no rate. A
///       Codex day × model row gains slot 4, the number of its requests that
///       had no rate. A cache written under 9 holds Fast turns at standard
///       rates and every Auto-review request unpriced.
///  11 — not used for Codex. It is the Claude cache's (1.67, Anthropic's
///       prices on 2026-12-23).
///  12 — 1.67: OpenAI's prices on 2026-12-23. Rows for GPT-6.1 Terra, GPT-6.2
///       Astra and Sol, GPT-6.3 Astra and GPT-6 and 6.2 Cyber, which had
///       borrowed another model's rate; GPT-5.6 Sol back at $5 / $30 from
///       2026-12-01; Fast for the new rows and for GPT-5.1, GPT-5.2 and
///       GPT-5.3 Codex; an Ultrafast turn at the Ultrafast rate
///       (`CodexPricingTable.ultrafastMultiplier`), not the standard one; and a
///       model with no row borrows its own family's rate first (Terra from
///       Terra). A cache written under 10 holds costs at the old table.
///  13 — not used for Codex. It is the Claude cache's (1.67).
///  14 — 1.68: OpenAI's prices on 2026-12-27. Rows for GPT-6 Rosalind, which
///       had borrowed GPT-6 Sol's rate (a fifth of its own), and for
///       GPT-Rosalind Research and Discovery, which had none; and
///       `gpt-5.5-cyber-preview` as GPT-5.5 Cyber's own price, not a borrowed
///       one. A cache written under 12 holds costs at the old table.
let costUsageCodexCacheRulesVersion: Int = 14

enum CostUsageCacheRules {
    /// The rules version a cache for `provider` must carry to be trusted.
    static func version(forProvider provider: String) -> Int {
        provider.lowercased() == "codex" ? costUsageCodexCacheRulesVersion : costUsageCachePricingVersion
    }
}

struct CostUsageCache: Codable {
    var version: Int = 1
    /// Rules version this cache was computed against. Loaded caches whose
    /// `pricingVersion` differs from `CostUsageCacheRules.version(forProvider:)`
    /// are treated as stale and returned as empty by `CostUsageCacheIO.load`.
    /// Default `0` so pre-version-bump on-disk files (no `pricingVersion` key)
    /// are invalidated as soon as we ship the first version > 0. The key keeps
    /// its old name so existing files still decode.
    var pricingVersion: Int = 0
    var lastScanUnixMs: Int64 = 0
    /// filePath -> file usage
    var files: [String: CostUsageFileUsage] = [:]
    /// dayKey -> model -> packed usage [input, cached, output, costNanos] for
    /// Codex, [input, cacheRead, cacheCreate, output, costNanos, messages] for
    /// Claude. For Codex this is rebuilt from `files` on every refresh, from the
    /// files that count (`CodexCopyResolver`).
    var days: [String: [String: [Int]]] = [:]
    /// Claude only (1.58, P1-4): project directory → the folder it was made
    /// from, for each directory one of whose transcripts recorded a `cwd`
    /// that leads back to it (`CostUsageScanner.learnClaudeProjectRoots`).
    /// Kept so a directory's transcripts are opened for it once, not on every
    /// refresh. A directory missing here is looked up again on the next
    /// refresh, a few transcripts at a time
    /// (`CostUsageScanner.claudeProjectLookupLimit`). Optional, so a cache
    /// written before 1.58 still loads; it has none yet.
    var projectRoots: [String: String]? = nil
    /// Codex only (1.59.1, N1): the archives (`*.jsonl.zst`) that could not
    /// be decoded, by path, with the size and modification date they had
    /// then. An archive never changes once written, so one recorded here is
    /// not decoded again until its size or date does; the entry goes when the
    /// archive is no longer listed. Optional, so an older cache still loads.
    var unreadableCodexArchives: [String: CostUsageFileStamp]? = nil
}

/// A file's size and modification date, as the cache compares them.
struct CostUsageFileStamp: Codable, Equatable {
    var mtimeUnixMs: Int64
    var size: Int64
}

/// Codex (1.58, P1-4): what a rollout's first line says about where it ran.
struct CostUsageFileProject: Codable, Equatable {
    /// `session_meta.payload.cwd` as written; nil when the line has none.
    var cwd: String?
    /// `ProjectPathNormalizer.repositoryHash` of `payload.git.repository_url`.
    /// The URL itself is never kept: it can carry a token or `user@host`.
    /// nil when the line has none.
    var repository: String?
}

struct CostUsageFileUsage: Codable {
    var mtimeUnixMs: Int64
    var size: Int64
    var days: [String: [String: [Int]]]
    var parsedBytes: Int64?
    var lastModel: String?
    /// Codex: the cumulative counter's baseline — the highest total counted
    /// so far, which never goes down (`CodexTokenAccountant`).
    var lastTotals: CostUsageCodexTotals?
    /// Codex: `session_meta.payload.session_id`, the conversation this file
    /// belongs to. A subagent's file carries its parent's, so this is a
    /// display identity (which conversation), never a counting one.
    var sessionId: String?
    /// Codex only: what the counting rules need to resume this file and to
    /// decide whether it is a copy of another. nil in a cache written before
    /// the 1.56 rules, and for Claude; a Codex entry without it is re-parsed
    /// from the start.
    var codex: CostUsageCodexFileState? = nil
    /// Claude only: what an incremental read of this log needs to count each
    /// response once. Kept while the log is being written to; nil otherwise,
    /// and a Claude log without it is read again from the start when it grows.
    var claude: CostUsageClaudeLogState? = nil
    /// Claude only (1.67): the responses this log is counted for
    /// (`CostUsageClaudeResponses`). The log of a branched conversation starts
    /// with a copy of the original's responses; this is how a scan knows which
    /// log counts them. Kept while the log is in the window, unlike `claude`.
    /// nil when the log is counted for none.
    var responses: Data? = nil
    /// Claude only (1.67): the logs that count the responses this one repeats.
    /// When one of them is deleted or gives a response up, this log is read
    /// again (`CostUsageScanner.readClaudeCopiesAgain`). nil for none.
    var copiesFrom: [String]? = nil
    /// Codex only (1.58, P1-4): where the session ran, from its first line.
    /// nil until that line has been read for it: an entry written before 1.58
    /// is given it by one more read of the first line
    /// (`CostUsageScanner.fillCodexProjects`), not by a re-parse.
    var project: CostUsageFileProject? = nil
}

/// What one Claude response adds to a log's totals, keyed by
/// `CostUsageAccountingRules.claudeResponseKey`.
struct CostUsageClaudeOpenRow: Codable, Equatable {
    var key: String
    var day: String
    /// The model as the log names it; `parseClaudeFile` normalizes it.
    var model: String
    /// [input, cacheRead, cacheCreate, output, costNanos]. All zero for a
    /// preliminary estimate, which is not billed.
    var packed: [Int]
    var incomplete: Bool

    /// A stable 64-bit hash of what a priced row adds. The cost is part of it:
    /// two lines with the same tokens can cost different amounts (the speed the
    /// response ran at, the 1-hour part of its cache writes, the line's time).
    /// Under one cache rules version the same line always costs the same.
    var fingerprint: UInt64 {
        let p = packed
        let text = "\(day)\u{1F}\(model)\u{1F}\(p[safeIdx: 0] ?? 0),\(p[safeIdx: 1] ?? 0),\(p[safeIdx: 2] ?? 0),\(p[safeIdx: 3] ?? 0),\(p[safeIdx: 4] ?? 0)\u{1F}\(incomplete ? 1 : 0)"
        return CostUsageClaudeLogState.stableHash(text)
    }
}

/// Per-log state of the Claude counting rules for a log still being written
/// to, so that an incremental read counts each response once, as a read of
/// the whole log would.
///
/// Two things can reach an incremental read for a response an earlier read
/// already counted: the rest of a response that was still streaming, and a
/// copy of an earlier line that Claude Code writes again further down the
/// same log (same message, request and usage, with its original timestamp).
struct CostUsageClaudeLogState: Codable, Equatable {
    /// The newest responses, latest first, with what each one added. A line of
    /// one of them read later replaces its contribution.
    var openRows: [CostUsageClaudeOpenRow] = []
    /// Every response counted in the log: 16 bytes each, a stable hash of its
    /// key followed by the `fingerprint` of the line that counts, both
    /// little-endian. A response found here that is no longer open is either
    /// the same line again, which adds nothing, or a different one, and then
    /// the log is read again from the start.
    var counted: Data = Data()

    /// FNV-1a, 64-bit, over UTF-8. Stable across launches, unlike `Hasher`.
    static func stableHash(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return hash
    }

    /// `counted` as key hash → fingerprint.
    func countedFingerprints() -> [UInt64: UInt64] {
        var map: [UInt64: UInt64] = [:]
        let bytes = [UInt8](counted)
        guard bytes.count % 16 == 0 else { return map }
        map.reserveCapacity(bytes.count / 16)
        func word(_ at: Int) -> UInt64 {
            var value: UInt64 = 0
            for i in 0..<8 { value |= UInt64(bytes[at + i]) << (8 * UInt64(i)) }
            return value
        }
        var offset = 0
        while offset < bytes.count {
            map[word(offset)] = word(offset + 8)
            offset += 16
        }
        return map
    }

    static func packCounted(_ map: [UInt64: UInt64]) -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(map.count * 16)
        for key in map.keys.sorted() {
            for word in [key, map[key] ?? 0] {
                for i in 0..<8 { bytes.append(UInt8(truncatingIfNeeded: word >> (8 * UInt64(i)))) }
            }
        }
        return Data(bytes)
    }
}

/// How `CostUsageFileUsage.responses` is stored: 8 bytes for each response, the
/// `CostUsageClaudeLogState.stableHash` of its key, little-endian, sorted.
enum CostUsageClaudeResponses {
    static func pack(_ hashes: Set<UInt64>) -> Data? {
        guard !hashes.isEmpty else { return nil }
        var data = Data(capacity: hashes.count * 8)
        for hash in hashes.sorted() {
            withUnsafeBytes(of: hash.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    static func hashes(in data: Data?) -> [UInt64] {
        guard let data, data.count % 8 == 0 else { return [] }
        return data.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: 8).map {
                UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: $0, as: UInt64.self))
            }
        }
    }
}

struct CostUsageCodexTotals: Codable, Equatable {
    var input: Int
    var cached: Int
    var output: Int
}

/// Per-file state of the Codex counting rules, persisted so an incremental
/// parse resumes with exactly the state a full parse would have reached.
struct CostUsageCodexFileState: Codable, Equatable {
    /// `session_meta.payload.id`: this rollout's own thread id. Two files that
    /// carry the same one are the same thread — a copy, or a later file that
    /// continues it — and `CodexCopyResolver` decides which.
    var rolloutId: String?
    /// session_meta names a parent (`parent_thread_id`, `forked_from_id`, or a
    /// `subagent` source): the file may begin with history copied from it.
    var isChild: Bool = false
    /// The first session_meta's time (`payload.timestamp`, else the line's),
    /// in Unix milliseconds. A child's events before it were copied in.
    var metaUnixMs: Int64?
    /// A child's `subagent_history_start_ordinal`: the number of the first
    /// line of its own history, as Codex wrote it. Whether the lines numbered
    /// before it were copied in is `copiedPrefix`.
    var historyStartOrdinal: Int?
    /// How the copied part of a child with a `historyStartOrdinal` was
    /// recognised; nil until it has been (`CodexTokenAccountant`).
    var copiedPrefix: CodexCopiedPrefix?
    /// The first line has been read for the file's identity (whether or not
    /// it held a readable session_meta). Later session_meta lines are the
    /// copied metadata of ancestors and never replace it.
    var sawMeta: Bool = false
    /// The file's first own event has been checked for an inherited baseline.
    var baselineChecked: Bool = false
    /// Token events this file counts as its own (after the copied-history rule),
    /// whether or not they added tokens.
    var eventCount: Int = 0
    var firstEventUnixMs: Int64?
    var lastEventUnixMs: Int64?
    /// session_meta says this is a subagent's rollout (`source`). nil for no.
    var isSubagent: Bool?
    /// session_meta (the first, or a repeat of it) names the thread this one
    /// was forked from (`forked_from_id` or another spelling). nil for no.
    var namesForkParent: Bool?
    /// A child with a history ordinal, until it counts its first tokens: the
    /// cumulative total it is known to start from — the last total of its
    /// copied events, or of an opening event that reported no request of its
    /// own (`CodexTokenAccountant` rule 4).
    var inheritedReference: CostUsageCodexTotals?
    /// Such a child has counted tokens. nil for not yet.
    var openingSettled: Bool?
    /// 1.60 (A4): the `service_tier` of the last `thread_settings_applied`
    /// read ("priority" is Fast, "ultrafast" Ultrafast). nil until one has
    /// been read. Kept so an incremental read knows the setting written before
    /// its offset.
    var serviceTier: String?
    /// 1.60 (A4): the tier the current turn runs on — `serviceTier` as it was
    /// at the last `task_started`, as upstream latches it. Its token counts
    /// are priced at this tier, including those an incremental read reaches.
    var turnServiceTier: String?
    /// 1.60 (A4): a turn has started and made no request yet, so a setting
    /// applied now is the one its requests run at. nil for no.
    var turnAwaitsRequest: Bool?
    /// 1.60 (A5): the file's own session_meta (its first line) has a
    /// non-blank `creator_account_id`: the session was created signed in
    /// with ChatGPT, which makes its Auto-review requests free. nil for no,
    /// or not known (a first line that could not be read).
    var hasCreatorAccountId: Bool?

    /// A subagent rollout without a history ordinal. Where its own history
    /// starts is decided from the whole file (`CodexTokenAccountant` rule 5),
    /// so it is always read from the first line, never resumed.
    var classifiesWholeFile: Bool { isSubagent == true && historyStartOrdinal == nil }
}

/// What marks the copied part of a child rollout that names a history
/// boundary (`subagent_history_start_ordinal`). Codex writes two shapes:
///
/// * A current child rollout copies its ancestor's history in *with* the
///   ancestor's session_meta, just after its own, and numbers its own history
///   from the boundary. The lines before the boundary are the ancestor's.
/// * Codex's migration of older subagent rollouts rewrites them without the
///   copied session_meta lines and moves the boundary to the end of the file,
///   so every line is numbered before it. The boundary marks nothing there:
///   the file holds the subagent's own work, which starts at the parent's
///   first inter-agent message to it. What comes before that message is the
///   parent's last requests, replayed.
enum CodexCopiedPrefix: String, Codable, Equatable {
    /// An ancestor's session_meta came before the boundary: the lines numbered
    /// before the boundary are copied history.
    case ancestorMetadata
    /// No copied session_meta; an inter-agent message came before the
    /// boundary: the token events before it were the parent's replayed tail,
    /// and everything after it counts.
    case interAgentMessage
    /// Neither came before the held events had to be decided — at the end of
    /// a read, or at a line numbered past the boundary: they counted, and so
    /// does the rest.
    case noMarker
}

// MARK: - Cache IO

enum CostUsageCacheIO {
    private static func defaultCacheRoot() -> URL {
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return root.appendingPathComponent("CLIPulse", isDirectory: true)
    }

    static func cacheFileURL(provider: String, cacheRoot: URL? = nil) -> URL {
        let root = cacheRoot ?? defaultCacheRoot()
        return root
            .appendingPathComponent("cost-usage", isDirectory: true)
            .appendingPathComponent("\(provider.lowercased())-v2.json", isDirectory: false)
    }

    static func load(provider: String, cacheRoot: URL? = nil) -> CostUsageCache {
        let url = cacheFileURL(provider: provider, cacheRoot: cacheRoot)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(CostUsageCache.self, from: data),
              decoded.version == 1,
              decoded.pricingVersion == CostUsageCacheRules.version(forProvider: provider),
              hasOnlyGregorianDayKeys(decoded) else {
            // Either schema-version drift OR pricing-rules drift —
            // both invalidate the cached cost numbers, both heal
            // automatically by returning an empty cache here so the
            // next scan re-parses every JSONL file with current rules.
            return CostUsageCache()
        }
        return decoded
    }

    /// A cache written while the scanner still followed the device calendar
    /// holds keys like `0008-09-17` (Japanese) or `2569-09-17` (Buddhist). The
    /// Gregorian scanner prunes those from `days`, but each file's entry keeps
    /// them along with its parsed offset, so the file is never re-read and its
    /// usage stays missing until it ages out of the window. Starting over costs
    /// one full re-parse, the same price a pricing bump pays; no version number
    /// is spent on it, and a cache that was already Gregorian is untouched.
    static func hasOnlyGregorianDayKeys(_ cache: CostUsageCache) -> Bool {
        guard cache.days.keys.allSatisfy(DayKey.isPlausible) else { return false }
        return cache.files.values.allSatisfy { file in
            file.days.keys.allSatisfy(DayKey.isPlausible)
        }
    }

    static func save(provider: String, cache: CostUsageCache, cacheRoot: URL? = nil) {
        let url = cacheFileURL(provider: provider, cacheRoot: cacheRoot)
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // Stamp the cache with the provider's current rules version on every
        // save. Otherwise a freshly-parsed cache could be saved with
        // pricingVersion=0 (the dataclass default) and look stale
        // immediately on the next load.
        var stamped = cache
        stamped.pricingVersion = CostUsageCacheRules.version(forProvider: provider)

        let tmp = dir.appendingPathComponent(".tmp-\(UUID().uuidString).json")
        guard let data = try? JSONEncoder().encode(stamped) else { return }
        do {
            try data.write(to: tmp, options: [.atomic])
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
        }
    }

    /// v1.9.4: wipe all `cost-usage/*.json` caches. Called by the "Force
    /// Rescan" button after the user grants new bookmarks, because stale
    /// subtractions from prior sandbox-blocked runs (where a root looked
    /// missing and `sign: -1` was applied to all its file days) can leave the
    /// disk cache reporting less than what the JSONLs actually contain.
    static func wipeAll(cacheRoot: URL? = nil) {
        let root = (cacheRoot ?? defaultCacheRoot()).appendingPathComponent("cost-usage", isDirectory: true)
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        try? FileManager.default.removeItem(at: root)
    }
}

#endif
