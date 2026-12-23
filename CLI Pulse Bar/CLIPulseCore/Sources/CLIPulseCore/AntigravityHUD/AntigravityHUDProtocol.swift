#if os(macOS)
import Foundation

// 1.66: Pulse Bridge v1, the local protocol of Antigravity HUD
// (https://github.com/JasonYeYuhe/antigravity-hud, PULSE_BRIDGE.md). The HUD
// is the server, on 127.0.0.1; CLI Pulse is a client. What crosses, both ways,
// is in this file.

/// What CLI Pulse tells Antigravity HUD: Antigravity's limits and when each
/// resets. Nothing else may be added here: no token, no account, no other
/// provider. The protocol also takes the plan's name, which a reading of the
/// limits does not have.
struct AntigravityHUDQuota: Encodable, Equatable, Sendable {
    struct Window: Encodable, Equatable, Sendable {
        let usedPct: Double
        let resetAt: String?
    }

    struct Pool: Encodable, Equatable, Sendable {
        let id: String
        let label: String
        let fiveHour: Window?
        let weekly: Window?
    }

    let provider = "antigravity"
    let updatedAt: String
    let pools: [Pool]

    /// nil when nothing was measured.
    init?(_ quota: GeminiCollector.AntigravityQuota, readAt: Date) {
        func window(_ group: GeminiCollector.AntigravityQuota.Group,
                    _ window: GeminiCollector.AntigravityQuota.Window) -> Window? {
            guard let bucket = quota.buckets.first(where: { $0.group == group && $0.window == window }),
                  bucket.remainingFraction.isFinite
            else { return nil }
            let used = (1 - min(max(bucket.remainingFraction, 0), 1)) * 100
            return Window(
                usedPct: (used * 10).rounded() / 10,
                resetAt: bucket.resetTime.flatMap(sharedISO8601Parse).map(sharedISO8601Formatter.string(from:)))
        }
        // Claude & GPT first: for a model it does not know, the HUD takes the
        // first pool.
        pools = [
            Pool(id: "claude-gpt", label: "Claude & GPT",
                 fiveHour: window(.claudeAndGPT, .fiveHour), weekly: window(.claudeAndGPT, .weekly)),
            Pool(id: "gemini", label: "Gemini",
                 fiveHour: window(.gemini, .fiveHour), weekly: window(.gemini, .weekly)),
        ].filter { $0.fiveHour != nil || $0.weekly != nil }
        guard !pools.isEmpty else { return nil }
        updatedAt = sharedISO8601Formatter.string(from: readAt)
    }
}

/// What CLI Pulse shows of the HUD's current Antigravity session. The answer
/// holds more (a hash of the session, its tools, the HUD's alerts, whose text
/// names the conversation): none of it is read.
public struct AntigravityHUDTelemetry: Equatable, Sendable {
    /// How full the context window is, 0 to 100.
    public let contextPercent: Double?
    /// How many tokens a turn adds to the context, on average.
    public let tokensPerTurn: Int?
    /// When the prompt cache goes cold; nil when it is.
    public var cacheExpiresAt: Date?
    /// When CLI Pulse got it.
    public let receivedAt: Date

    public init(contextPercent: Double?, tokensPerTurn: Int?, cacheExpiresAt: Date?, receivedAt: Date) {
        self.contextPercent = contextPercent
        self.tokensPerTurn = tokensPerTurn
        self.cacheExpiresAt = cacheExpiresAt
        self.receivedAt = receivedAt
    }

    /// nil when this is not version 2 of the HUD's telemetry. With no session,
    /// every figure is nil.
    init?(_ data: Data, receivedAt: Date) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["schemaVersion"] as? NSNumber)?.intValue == 2,
              json["source"] as? String == "antigravity-hud"
        else { return nil }
        let session = json["activeSession"] as? [String: Any]
        let percent = (session?["contextPct"] as? NSNumber)?.doubleValue
        contextPercent = percent.map { min(max($0, 0), 100) }
        let delta = ((session?["burnRate"] as? [String: Any])?["avgDeltaPerTurn"] as? NSNumber)?.doubleValue
        tokensPerTurn = delta.flatMap { $0 > 0 && $0 < 1e9 ? Int($0.rounded()) : nil }
        cacheExpiresAt = (session?["cacheExpiresAt"] as? String).flatMap(sharedISO8601Parse)
            .flatMap { $0 > receivedAt ? $0 : nil }
        self.receivedAt = receivedAt
    }

    /// Nothing to show `now`: a cache that went cold is no figure.
    func isEmpty(at now: Date) -> Bool {
        contextPercent == nil && tokensPerTurn == nil && (cacheExpiresAt ?? .distantPast) <= now
    }
}

/// What the HUD gave CLI Pulse when the user clicked Allow there, as kept in
/// CLI Pulse's keychain.
struct AntigravityHUDCredential: Codable, Equatable, Sendable {
    static let readScope = "read:telemetry"
    static let writeScope = "write:quota"

    let token: String
    let clientID: String?
    let scopes: [String]
}

/// A pairing the HUD is asking its user about.
struct AntigravityHUDPairRequest: Equatable, Sendable {
    let requestID: String
    let code: String
    let expiresAt: Date?
}

enum AntigravityHUDPairAnswer: Equatable, Sendable {
    case pending
    case denied
    case expired
    case approved(AntigravityHUDCredential)
}
#endif
