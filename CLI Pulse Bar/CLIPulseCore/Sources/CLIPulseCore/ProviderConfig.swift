import Foundation
import SwiftUI

// MARK: - Provider Configuration (local state, not from API)

/// Non-sensitive fields that persist in UserDefaults.
/// Secrets (apiKey, manualCookieHeader) are stored/loaded separately via Keychain.
public struct ProviderConfig: Codable, Identifiable, Sendable {
    public let accountID: UUID
    public let kind: ProviderKind
    public var isEnabled: Bool
    public var sortOrder: Int
    public var sourceMode: SourceType
    public var cookieSource: CookieSource?
    public var accountLabel: String?
    public var planOverride: String?
    /// Revision of the latest manual-plan edit, including an explicit clear.
    /// Kept separate from `planOverride` so nil can be synchronized as a
    /// user-confirmed removal instead of looking like missing evidence.
    public var planOverrideUpdatedAt: Date?
    /// CLIPulse/Supabase user that may receive this account's normalized
    /// metadata and quota snapshots. Nil means local-only/unclaimed.
    public var syncOwnerUserID: String?
    /// When true, this account must use only its account-scoped credentials.
    /// Machine-global CLI/helper/environment credentials remain available to
    /// legacy configs where the field is absent.
    public var sharedCredentialFallbackDisabled: Bool?
    /// Exactly one account created by the provider-to-account metadata
    /// migration may copy the retained provider-scoped rollback secret.
    /// New accounts default to nil and can never claim that shared slot.
    public var legacySecretMigrationEligible: Bool?
    /// v1.23.0 G3 (CodexBar parity, dark/opt-in): when true, the Gemini
    /// collector may fall back to the vendored `GeminiStatusProbe`
    /// (Gemini-CLI-package OAuth path) *only* when its own
    /// Keychain/file credential path has no usable token. Optional ⇒
    /// absent in existing serialized configs ⇒ decodes nil ⇒ OFF ⇒
    /// byte-identical production behavior (same dark-safe pattern as
    /// `cookieSource`). Gemini-only; ignored by other providers.
    public var geminiCliProbeFallback: Bool?

    // Transient — never encoded into UserDefaults.  Populated at runtime from Keychain.
    public var apiKey: String?
    public var manualCookieHeader: String?

    public var id: UUID { accountID }

    // Only encode non-sensitive fields to UserDefaults
    private enum CodingKeys: String, CodingKey {
        case accountID, kind, isEnabled, sortOrder, sourceMode, cookieSource, accountLabel, planOverride
        case planOverrideUpdatedAt
        case syncOwnerUserID
        case sharedCredentialFallbackDisabled
        case legacySecretMigrationEligible
        case geminiCliProbeFallback
    }

    public init(
        kind: ProviderKind,
        accountID: UUID = UUID(),
        isEnabled: Bool = true,
        sortOrder: Int = 0,
        sourceMode: SourceType = .auto,
        apiKey: String? = nil,
        cookieSource: CookieSource? = nil,
        manualCookieHeader: String? = nil,
        accountLabel: String? = nil,
        planOverride: String? = nil,
        planOverrideUpdatedAt: Date? = nil,
        syncOwnerUserID: String? = nil,
        sharedCredentialFallbackDisabled: Bool? = nil,
        legacySecretMigrationEligible: Bool? = nil,
        geminiCliProbeFallback: Bool? = nil
    ) {
        self.accountID = accountID
        self.kind = kind
        self.isEnabled = isEnabled
        self.sortOrder = sortOrder
        self.sourceMode = sourceMode
        self.apiKey = apiKey
        self.cookieSource = cookieSource
        self.manualCookieHeader = manualCookieHeader
        self.accountLabel = accountLabel
        self.planOverride = planOverride
        self.planOverrideUpdatedAt = planOverrideUpdatedAt
        self.syncOwnerUserID =
            ProviderAccountSyncOwnership.normalizedUserID(
                syncOwnerUserID
            )
        self.sharedCredentialFallbackDisabled =
            sharedCredentialFallbackDisabled
        self.legacySecretMigrationEligible =
            legacySecretMigrationEligible
        self.geminiCliProbeFallback = geminiCliProbeFallback
    }

    public mutating func setPlanOverride(
        _ value: String?,
        changedAt: Date = Date()
    ) {
        let normalized = value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let nextValue =
            normalized?.isEmpty == false ? normalized : nil
        guard planOverride != nextValue else { return }
        planOverride = nextValue
        planOverrideUpdatedAt = changedAt
    }

    /// One enabled account per offered provider. Retired providers get none
    /// (`ProviderKind.offered`).
    public static func defaults() -> [ProviderConfig] {
        ProviderKind.offered.enumerated().map { index, kind in
            ProviderConfig(kind: kind, isEnabled: true, sortOrder: index)
        }
    }

    /// Whether this provider has any credentials configured
    public var hasCredentials: Bool {
        (apiKey != nil && !(apiKey?.isEmpty ?? true)) ||
        (manualCookieHeader != nil && !(manualCookieHeader?.isEmpty ?? true)) ||
        cookieSource != nil
    }

    // MARK: - Keychain secret helpers

    private static func legacyKeychainKey(_ kind: ProviderKind, _ suffix: String) -> String {
        "cli_pulse_provider_\(kind.rawValue)_\(suffix)"
    }

    private static func accountKeychainKey(_ accountID: UUID, _ suffix: String) -> String {
        "cli_pulse_provider_account_\(accountID.uuidString)_\(suffix)"
    }

    private static func migrationMarkerKey(_ accountID: UUID, _ suffix: String) -> String {
        "\(accountKeychainKey(accountID, suffix))_legacy_migrated"
    }

    /// Access group for per-account secrets. On macOS the items are written
    /// with the shared app-group access group so the LoginItem helper can read
    /// them (see `KeychainHelper.migrateToSharedGroup`). 1.64 (SEN-1): that
    /// alone does not keep macOS's access-list dialog away for these
    /// legacy-keychain items (`KeychainHelper.sharedAccessGroup`; reading them
    /// quietly is follow-up SEN-1b). On iOS/watchOS there is no
    /// cross-process helper reading these items, so we keep `nil` (no group) —
    /// byte-identical to pre-2026-06-26 behavior, and no iOS entitlement change
    /// is required.
    static var secretsAccessGroup: String? {
        #if os(macOS)
        return KeychainHelper.sharedAccessGroup
        #else
        return nil
        #endif
    }

    /// Save this config's secrets to Keychain. Call after mutating apiKey / manualCookieHeader.
    @discardableResult
    public func saveSecrets() -> Bool {
        saveSecrets(using: KeychainProviderSecretStore())
    }

    @discardableResult
    func saveSecrets(
        using store: any ProviderSecretStoring
    ) -> Bool {
        let apiKeySaved =
            persistSecret(
                apiKey,
                suffix: "apiKey",
                using: store
            )
        let cookieSaved =
            persistSecret(
                manualCookieHeader,
                suffix: "cookie",
                using: store
            )
        return apiKeySaved && cookieSaved
    }

    /// Load secrets from Keychain into the in-memory fields.
    public mutating func loadSecrets() {
        loadSecrets(using: KeychainProviderSecretStore())
    }

    mutating func loadSecrets(using store: any ProviderSecretStoring) {
        apiKey = loadSecret(suffix: "apiKey", using: store)
        manualCookieHeader = loadSecret(suffix: "cookie", using: store)
    }

    /// Remove all Keychain entries for this account.
    @discardableResult
    public func deleteSecrets() -> Bool {
        deleteSecrets(using: KeychainProviderSecretStore())
    }

    @discardableResult
    func deleteSecrets(
        using store: any ProviderSecretStoring
    ) -> Bool {
        let apiKeyDeleted =
            persistSecret(nil, suffix: "apiKey", using: store)
        let cookieDeleted =
            persistSecret(nil, suffix: "cookie", using: store)
        return apiKeyDeleted && cookieDeleted
    }

    @discardableResult
    private func persistSecret(
        _ value: String?,
        suffix: String,
        using store: any ProviderSecretStoring
    ) -> Bool {
        let group = Self.secretsAccessGroup
        let accountKey = Self.accountKeychainKey(accountID, suffix)
        let markerKey = Self.migrationMarkerKey(accountID, suffix)

        if let value, !value.isEmpty {
            guard store.save(
                key: accountKey,
                value: value,
                accessGroup: group
            ) else {
                return false
            }
            guard store.load(key: accountKey, accessGroup: group) == value else {
                return false
            }
        } else {
            guard
                store.delete(
                    key: accountKey,
                    accessGroup: group
                ),
                store.load(
                    key: accountKey,
                    accessGroup: group
                ) == nil
            else {
                return false
            }
        }

        guard store.save(
            key: markerKey,
            value: "1",
            accessGroup: group
        ) else {
            return false
        }
        return store.load(
            key: markerKey,
            accessGroup: group
        ) == "1"
    }

    private func loadSecret(
        suffix: String,
        using store: any ProviderSecretStoring
    ) -> String? {
        let group = Self.secretsAccessGroup
        let accountKey = Self.accountKeychainKey(accountID, suffix)
        let markerKey = Self.migrationMarkerKey(accountID, suffix)

        if let accountValue = store.load(key: accountKey, accessGroup: group) {
            store.save(key: markerKey, value: "1", accessGroup: group)
            return accountValue.isEmpty ? nil : accountValue
        }

        if store.load(key: markerKey, accessGroup: group) == "1" {
            return nil
        }

        guard legacySecretMigrationEligible == true else {
            return nil
        }

        let legacyKey = Self.legacyKeychainKey(kind, suffix)
        guard
            let legacyValue = store.load(key: legacyKey, accessGroup: group),
            !legacyValue.isEmpty
        else {
            return nil
        }

        guard store.save(
            key: accountKey,
            value: legacyValue,
            accessGroup: group
        ) else {
            return legacyValue
        }
        guard store.load(key: accountKey, accessGroup: group) == legacyValue else {
            return legacyValue
        }
        _ = store.save(
            key: markerKey,
            value: "1",
            accessGroup: group
        )
        return legacyValue
    }
}

// MARK: - Cookie Source

public enum CookieSource: String, Codable, CaseIterable, Sendable {
    /// CodexBar-parity G1: auto-import the session cookie from any installed
    /// browser (macOS only, via SweetCookieKit). Opt-in — existing configs
    /// keep `nil`/`.manual` and behave exactly as before. Not offered on
    /// iOS/watchOS (no browser cookie stores there), nor, from 1.65, in the App
    /// Store build on the Mac (`offered(readsBrowserStores:)`).
    case automatic = "Automatic"
    case safari = "Safari"
    case chrome = "Chrome"
    case firefox = "Firefox"
    case manual = "Manual"

    /// Browser names are product names and render as written.
    public var localizedName: String {
        switch self {
        case .automatic: return L10n.providerConfig.cookieSourceAutomatic
        case .safari, .chrome, .firefox: return rawValue
        case .manual: return L10n.providerConfig.cookieSourceManual
        }
    }

    /// 1.65: the sources the provider editor offers. Automatic reads the
    /// browsers' cookie stores, which an iPhone does not have and the App
    /// Sandbox hides.
    public static func offered(readsBrowserStores: Bool) -> [CookieSource] {
        readsBrowserStores ? allCases : allCases.filter { $0 != .automatic }
    }

    /// 1.65: what the Mac's editor shows selected for a saved choice. Cursor
    /// imports by default, so "never set" is Automatic there; where nothing
    /// can be imported, both are Manual, with its paste field.
    public static func editorSelection(
        saved: CookieSource?, kind: ProviderKind, readsBrowserStores: Bool
    ) -> CookieSource? {
        let effective = saved ?? (kind == .cursor ? .automatic : nil)
        return effective == .automatic && !readsBrowserStores ? .manual : effective
    }
}

// MARK: - Usage Tier (e.g., Pro/Flash/Flash Lite for Gemini)

public struct UsageTier: Codable, Identifiable, Sendable {
    public let name: String
    public let usage: Int
    public let quota: Int?
    public let remaining: Int?
    public let resetTime: String?
    /// Window length in minutes (5h = 300, weekly = 10080). v1.30: carried so
    /// the expected-pace bar marker uses the correct per-window duration. nil:
    /// the marker goes by the tier's name, or is not drawn. Optional +
    /// back-compat.
    public let windowMinutes: Int?
    /// `.credits` marks Codex's credits balance (`CodexCreditsBalance`): drawn
    /// as "N credits left" with no bar, never as a share of a window. Set only
    /// by `AppState.computedProviderDetails`, which knows the provider; the
    /// initializer that takes it is internal, so no view can set it.
    public let role: TierRole?

    public var id: String { name }

    public var usagePercent: Double {
        guard let quota = quota, quota > 0 else { return 0 }
        let used = quota - (remaining ?? 0)
        return min(1.0, Double(used) / Double(quota))
    }

    /// "N credits left" for the credits balance; nil for a window.
    public var creditsLeftText: String? {
        guard role == .credits else { return nil }
        return CodexCreditsBalance.leftText(units: remaining ?? 0)
    }

    public init(name: String, usage: Int, quota: Int?, remaining: Int?, resetTime: String?,
                windowMinutes: Int? = nil) {
        self.init(name: name, usage: usage, quota: quota, remaining: remaining,
                  resetTime: resetTime, windowMinutes: windowMinutes, role: nil)
    }

    /// Internal on purpose. `TierRole.credits` is not reserved for Codex (it
    /// also names other providers' extra usage), and `creditsLeftText` reads
    /// any `.credits` tier as a Codex balance at Codex's scale, so only code
    /// that has checked the provider (`CodexCreditsBalance.isBalance`) may set it.
    init(name: String, usage: Int, quota: Int?, remaining: Int?, resetTime: String?,
         windowMinutes: Int? = nil, role: TierRole?) {
        self.name = name
        self.usage = usage
        self.quota = quota
        self.remaining = remaining
        self.resetTime = resetTime
        self.windowMinutes = windowMinutes
        self.role = role
    }
}

// MARK: - Enhanced Provider Detail (combines API data + local config)

public struct ProviderDetail: Identifiable, Equatable {
    public static func == (lhs: ProviderDetail, rhs: ProviderDetail) -> Bool {
        lhs.id == rhs.id &&
        lhs.config.isEnabled == rhs.config.isEnabled &&
        lhs.config.sortOrder == rhs.config.sortOrder &&
        lhs.operationalStatus == rhs.operationalStatus &&
        lhs.sourceType == rhs.sourceType
    }

    public let provider: ProviderUsage
    public var config: ProviderConfig
    public var tiers: [UsageTier]
    public var operationalStatus: ProviderStatus
    public var accountEmail: String?
    public var planType: String?
    public var sourceType: SourceType
    public var version: String?

    public var id: String { provider.id }

    public init(
        provider: ProviderUsage,
        config: ProviderConfig,
        tiers: [UsageTier] = [],
        operationalStatus: ProviderStatus = .operational,
        accountEmail: String? = nil,
        planType: String? = nil,
        sourceType: SourceType = .auto,
        version: String? = nil
    ) {
        self.provider = provider
        self.config = config
        self.tiers = tiers
        self.operationalStatus = operationalStatus
        self.accountEmail = accountEmail
        self.planType = planType
        self.sourceType = sourceType
        self.version = version
    }
}

// MARK: - Menu Bar Display Mode

public enum MenuBarDisplayMode: String, Codable, CaseIterable, Sendable {
    case icon = "Icon"
    case percent = "Percent"
    case pace = "Pace"
    case mostUsed = "Most Used"

    public var localizedName: String {
        switch self {
        case .icon: return L10n.display.icon
        case .percent: return L10n.display.percent
        case .pace: return L10n.display.pace
        case .mostUsed: return L10n.display.mostUsed
        }
    }

    public var description: String {
        switch self {
        case .icon: return L10n.display.iconDescription
        case .percent: return L10n.display.percentDescription
        case .pace: return L10n.display.paceDescription
        case .mostUsed: return L10n.display.mostUsedDescription
        }
    }
}

// MARK: - Menu Bar Content Mode


// MARK: - Provider Descriptor (metadata + capabilities)

public struct ProviderDescriptor: Sendable {
    public let kind: ProviderKind
    public let displayName: String
    public let category: ProviderCategory
    public let supportedSources: [SourceType]
    public let supportsQuota: Bool
    public let supportsExactCost: Bool
    public let supportsCredits: Bool
    public let supportsStatusPolling: Bool
    public let requiresHelperBackend: Bool
    public let cliNames: [String]
    public let webDomain: String?

    public init(
        kind: ProviderKind,
        displayName: String,
        category: ProviderCategory,
        supportedSources: [SourceType],
        supportsQuota: Bool = true,
        supportsExactCost: Bool = false,
        supportsCredits: Bool = false,
        supportsStatusPolling: Bool = false,
        requiresHelperBackend: Bool = false,
        cliNames: [String] = [],
        webDomain: String? = nil
    ) {
        self.kind = kind
        self.displayName = displayName
        self.category = category
        self.supportedSources = supportedSources
        self.supportsQuota = supportsQuota
        self.supportsExactCost = supportsExactCost
        self.supportsCredits = supportsCredits
        self.supportsStatusPolling = supportsStatusPolling
        self.requiresHelperBackend = requiresHelperBackend
        self.cliNames = cliNames
        self.webDomain = webDomain
    }
}

// MARK: - Provider Registry

public enum ProviderRegistry {
    public static let all: [ProviderKind: ProviderDescriptor] = {
        var registry: [ProviderKind: ProviderDescriptor] = [:]
        for d in descriptors { registry[d.kind] = d }
        return registry
    }()

    public static func descriptor(for kind: ProviderKind) -> ProviderDescriptor {
        all[kind] ?? ProviderDescriptor(
            kind: kind, displayName: kind.rawValue, category: .cloud,
            supportedSources: [.auto]
        )
    }

    private static let descriptors: [ProviderDescriptor] = [
        ProviderDescriptor(
            kind: .codex, displayName: "Codex (OpenAI)", category: .cloud,
            supportedSources: [.auto, .web, .cli, .oauth, .api],
            supportsQuota: true, supportsExactCost: true, supportsCredits: true,
            supportsStatusPolling: true, requiresHelperBackend: true,
            cliNames: ["codex"], webDomain: "chatgpt.com"
        ),
        ProviderDescriptor(
            kind: .claude, displayName: "Claude (Anthropic)", category: .cloud,
            supportedSources: [.auto, .web, .cli, .oauth, .api],
            supportsQuota: true, supportsExactCost: true, supportsCredits: true,
            supportsStatusPolling: true, requiresHelperBackend: true,
            cliNames: ["claude"], webDomain: "claude.ai"
        ),
        ProviderDescriptor(
            kind: .gemini, displayName: "Gemini (Google)", category: .cloud,
            supportedSources: [.auto, .web, .oauth, .api],
            supportsQuota: true, supportsExactCost: false, supportsCredits: true,
            supportsStatusPolling: true, requiresHelperBackend: true,
            cliNames: ["gemini"], webDomain: "aistudio.google.com"
        ),
        ProviderDescriptor(
            kind: .cursor, displayName: "Cursor", category: .ide,
            supportedSources: [.auto, .web, .local],
            supportsQuota: true, supportsExactCost: false,
            supportsStatusPolling: true, requiresHelperBackend: true,
            cliNames: ["cursor"], webDomain: "cursor.com"
        ),
        ProviderDescriptor(
            kind: .copilot, displayName: "GitHub Copilot", category: .ide,
            supportedSources: [.auto, .web, .oauth],
            supportsQuota: true, supportsExactCost: false,
            supportsStatusPolling: true, requiresHelperBackend: true,
            cliNames: ["copilot"], webDomain: "github.com"
        ),
        ProviderDescriptor(
            kind: .openCode, displayName: "OpenCode", category: .cloud,
            supportedSources: [.auto, .cli],
            supportsQuota: true, requiresHelperBackend: true,
            cliNames: ["opencode"]
        ),
        ProviderDescriptor(
            kind: .droid, displayName: "Droid / Factory", category: .cloud,
            supportedSources: [.auto, .web, .api],
            supportsQuota: true, requiresHelperBackend: true,
            cliNames: ["droid", "factory"], webDomain: "factory.ai"
        ),
        ProviderDescriptor(
            kind: .antigravity, displayName: "Antigravity", category: .cloud,
            supportedSources: [.auto, .local],
            supportsQuota: true, requiresHelperBackend: true,
            cliNames: ["antigravity"]
        ),
        ProviderDescriptor(
            kind: .zai, displayName: "z.ai", category: .cloud,
            supportedSources: [.auto, .api],
            supportsQuota: true, requiresHelperBackend: true,
            cliNames: ["zai"], webDomain: "z.ai"
        ),
        ProviderDescriptor(
            // Zhipu AI (智谱) GLM platform — prepaid token credits via
            // open.bigmodel.cn. GLM had a ProviderKind case + a registered
            // GLMCollector but NO descriptor, so it fell back to the synthetic
            // `[.auto]`-only registry entry: its API-key field never rendered
            // in the editor (ProviderConfigEditor gates that on supportedSources
            // containing `.api`), so even manual key entry was effectively
            // broken. `supportsCredits`/`supportsQuota` mirror GLMCollector,
            // which emits `.credits` (balance) or `.statusOnly`, never a quota
            // window. cliNames folds the CodexBar aliases (zhipu, chatglm) for
            // parity; NOTE: process auto-detection is driven solely by
            // LocalScanner's GLM pattern, not by cliNames.
            kind: .glm, displayName: "GLM (智谱)", category: .cloud,
            supportedSources: [.auto, .api],
            supportsQuota: false, supportsExactCost: false, supportsCredits: true,
            requiresHelperBackend: false,
            cliNames: ["glm", "zhipu", "chatglm"], webDomain: "open.bigmodel.cn"
        ),
        ProviderDescriptor(
            kind: .minimax, displayName: "MiniMax", category: .cloud,
            supportedSources: [.auto, .web, .api],
            supportsQuota: true, requiresHelperBackend: true,
            cliNames: ["minimax"], webDomain: "minimax.io"
        ),
        ProviderDescriptor(
            kind: .augment, displayName: "Augment", category: .ide,
            supportedSources: [.auto, .local],
            supportsQuota: true, requiresHelperBackend: true,
            cliNames: ["augment"]
        ),
        ProviderDescriptor(
            kind: .jetbrainsAI, displayName: "JetBrains AI", category: .ide,
            supportedSources: [.auto, .local],
            supportsQuota: true, requiresHelperBackend: true,
            cliNames: ["jbai"]
        ),
        ProviderDescriptor(
            kind: .kimiK2, displayName: "Kimi K2 (Moonshot)", category: .cloud,
            supportedSources: [.auto, .api],
            supportsQuota: true, requiresHelperBackend: true,
            cliNames: ["kimi-k2"], webDomain: "kimi.moonshot.cn"
        ),
        ProviderDescriptor(
            kind: .kimi, displayName: "Kimi (Moonshot)", category: .cloud,
            supportedSources: [.auto, .web, .api],
            supportsQuota: true, requiresHelperBackend: true,
            cliNames: ["kimi"], webDomain: "kimi.moonshot.cn"
        ),
        ProviderDescriptor(
            kind: .amp, displayName: "Amp", category: .cloud,
            supportedSources: [.auto, .web, .api],
            supportsQuota: true, requiresHelperBackend: true,
            cliNames: ["amp"], webDomain: "amp.dev"
        ),
        ProviderDescriptor(
            kind: .synthetic, displayName: "Synthetic", category: .cloud,
            supportedSources: [.auto],
            supportsQuota: true
        ),
        ProviderDescriptor(
            kind: .warp, displayName: "Warp", category: .cloud,
            supportedSources: [.auto, .api],
            supportsQuota: true, requiresHelperBackend: true,
            cliNames: ["warp"], webDomain: "warp.dev"
        ),
        ProviderDescriptor(
            kind: .kilo, displayName: "Kilo Code", category: .cloud,
            supportedSources: [.auto, .api],
            supportsQuota: true, requiresHelperBackend: true,
            cliNames: ["kilo"]
        ),
        ProviderDescriptor(
            kind: .ollama, displayName: "Ollama (Local)", category: .local,
            supportedSources: [.auto, .local, .api],
            supportsQuota: false, supportsExactCost: false,
            cliNames: ["ollama"]
        ),
        ProviderDescriptor(
            kind: .openRouter, displayName: "OpenRouter", category: .aggregator,
            supportedSources: [.auto, .api],
            supportsQuota: true, supportsExactCost: true, supportsCredits: true,
            requiresHelperBackend: true,
            cliNames: ["openrouter"], webDomain: "openrouter.ai"
        ),
        ProviderDescriptor(
            kind: .alibaba, displayName: "Alibaba Coding Plan", category: .cloud,
            supportedSources: [.auto, .web, .api],
            supportsQuota: true, requiresHelperBackend: true,
            cliNames: ["alibaba", "tongyi"], webDomain: "tongyi.aliyun.com"
        ),
        ProviderDescriptor(
            kind: .kiro, displayName: "Kiro (AWS)", category: .ide,
            supportedSources: [.auto, .cli],
            supportsQuota: true, requiresHelperBackend: true,
            cliNames: ["kiro"]
        ),
        ProviderDescriptor(
            kind: .vertexAI, displayName: "Vertex AI (Google Cloud)", category: .cloud,
            // v1.23.0 Phase B-2: real collector via gcloud ADC (OAuth
            // user creds) — drop `.api` (no API-key path);
            // exactCost:false (fetcher returns only a usage %, no $);
            // requiresHelperBackend false (in-app now, metadata-only).
            supportedSources: [.auto, .oauth],
            supportsQuota: true, supportsExactCost: false,
            requiresHelperBackend: false,
            webDomain: "console.cloud.google.com"
        ),
        ProviderDescriptor(
            kind: .perplexity, displayName: "Perplexity", category: .cloud,
            // v1.23.0 Phase B-1: real cookie-based collector — `.web`
            // so the auth UI asks for a session cookie, not an API key
            // (Gemini Phase-B R1 Q3); requiresHelperBackend flipped
            // false (now collected in-app; the flag is metadata-only).
            supportedSources: [.auto, .web],
            supportsQuota: true, supportsExactCost: true,
            requiresHelperBackend: false,
            cliNames: ["perplexity", "pplx"], webDomain: "perplexity.ai"
        ),
        ProviderDescriptor(
            // v1.23.0 Phase C-1 (CodexBar parity): new api-key
            // provider — Bearer key, single billing endpoint.
            kind: .crof, displayName: "Crof", category: .cloud,
            supportedSources: [.auto, .api],
            supportsQuota: true, supportsExactCost: false, supportsCredits: true,
            requiresHelperBackend: false,
            cliNames: ["crof"], webDomain: "crof.ai"
        ),
        ProviderDescriptor(
            // v1.23.0 Phase C-2 (CodexBar parity): credits-only
            // (uncapped balance, no quota cap). Bearer api-key.
            kind: .deepseek, displayName: "DeepSeek", category: .cloud,
            supportedSources: [.auto, .api],
            supportsQuota: false, supportsExactCost: false, supportsCredits: true,
            requiresHelperBackend: false,
            cliNames: ["deepseek"], webDomain: "platform.deepseek.com"
        ),
        ProviderDescriptor(
            // v1.23.0 Phase C-3: real character-quota collector
            // (xi-api-key header — not Bearer). Cap + reset_unix.
            kind: .elevenLabs, displayName: "ElevenLabs", category: .cloud,
            supportedSources: [.auto, .api],
            supportsQuota: true, supportsExactCost: false, supportsCredits: false,
            requiresHelperBackend: false,
            cliNames: ["elevenlabs", "eleven-labs"], webDomain: "elevenlabs.io"
        ),
        ProviderDescriptor(
            // v1.23.0 Phase C-4: credits provider with USD + DIEM
            // dual currency (DIEM optionally has an epoch allocation
            // cap → surfaced via per-currency TierDTOs, not top-level
            // quota — `.credits` consistency with DeepSeek precedent).
            kind: .venice, displayName: "Venice", category: .cloud,
            supportedSources: [.auto, .api],
            supportsQuota: false, supportsExactCost: false, supportsCredits: true,
            requiresHelperBackend: false,
            cliNames: ["venice"], webDomain: "venice.ai"
        ),
        ProviderDescriptor(
            // v1.23.0 Phase C-5: status-only deployment validator. No
            // quota/credits number — a tiny "ping" chat-completion
            // confirms the deployment is reachable and surfaces the
            // resolved model. Multi-field config (key + endpoint +
            // deployment + api-version) comes from env (AZURE_OPENAI_*),
            // since ProviderConfig only stores `apiKey`.
            kind: .azureOpenAI, displayName: "Azure OpenAI", category: .cloud,
            supportedSources: [.auto, .api],
            supportsQuota: false, supportsExactCost: false, supportsCredits: false,
            requiresHelperBackend: false,
            cliNames: ["azure-openai", "azureopenai", "aoai"], webDomain: "ai.azure.com"
        ),
        ProviderDescriptor(
            // v1.23.0 Phase C-6: credits provider with a hard cap + reset
            // ⇒ .quota gauge (ElevenLabs precedent). Bearer api-key, primary
            // POST /api/v1/usage; best-effort GET /api/user/subscription
            // enriches weekly window + tier (concurrent, ~2s grace-bounded).
            kind: .codebuff, displayName: "Codebuff", category: .cloud,
            supportedSources: [.auto, .api],
            supportsQuota: true, supportsExactCost: false, supportsCredits: true,
            requiresHelperBackend: false,
            cliNames: ["codebuff", "manicode"], webDomain: "codebuff.com"
        ),
        ProviderDescriptor(
            // v1.23.0 Phase C-7: status-only usage reporter. No quota /
            // credits denominator — aggregates absolute usage counts
            // (requests / audio hours / tokens) across projects.
            // `Authorization: Token <key>` (not Bearer). Auto-discovers
            // projects (capped + concurrent + absolute-timeout bounded);
            // DEEPGRAM_PROJECT_ID pins a single project.
            kind: .deepgram, displayName: "Deepgram", category: .cloud,
            supportedSources: [.auto, .api],
            supportsQuota: false, supportsExactCost: false, supportsCredits: false,
            requiresHelperBackend: false,
            cliNames: ["deepgram", "dg"], webDomain: "deepgram.com"
        ),
        ProviderDescriptor(
            // v1.23.0 Phase C-8: cookie collector — `session_id` value sent
            // as a Bearer token (not a Cookie header); `.web` so the auth UI
            // asks for a session cookie. Two capped credit pools → `.quota`
            // (supportsCredits:false ⇒ treated as quota, per scoping).
            kind: .manus, displayName: "Manus", category: .cloud,
            supportedSources: [.auto, .web],
            supportsQuota: true, supportsExactCost: false, supportsCredits: false,
            requiresHelperBackend: false,
            cliNames: ["manus"], webDomain: "manus.im"
        ),
        ProviderDescriptor(
            // v1.23.0 Phase C-9: cookie collector — full Cookie header
            // passthrough (multi-cookie; not a Bearer like Manus). 2 endpoints
            // (compute-points required + billing bounded) → `.quota` compute
            // points (supportsCredits:false ⇒ quota).
            kind: .abacus, displayName: "Abacus AI", category: .cloud,
            supportedSources: [.auto, .web],
            supportsQuota: true, supportsExactCost: false, supportsCredits: false,
            requiresHelperBackend: false,
            cliNames: ["abacus"], webDomain: "abacus.ai"
        ),
        ProviderDescriptor(
            // v1.23.0 Phase C-10: cookie collector — pay-as-you-go, no quota
            // cap/balance ⇒ `.statusOnly` carrying exact month-to-date spend
            // (supportsExactCost:true). Cookie header (ory_session_* + csrftoken).
            kind: .mistral, displayName: "Mistral", category: .cloud,
            supportedSources: [.auto, .web],
            supportsQuota: false, supportsExactCost: true, supportsCredits: false,
            requiresHelperBackend: false,
            cliNames: ["mistral", "mistral-ai"], webDomain: "mistral.ai"
        ),
        ProviderDescriptor(
            // v1.23.0 Phase C-11: cookie collector — USD `.credits` (monthly
            // grant cap from a static plan catalog + 3 balance pools).
            // better-auth.session_token cookie.
            kind: .commandCode, displayName: "Command Code", category: .cloud,
            supportedSources: [.auto, .web],
            supportsQuota: false, supportsExactCost: true, supportsCredits: true,
            requiresHelperBackend: false,
            cliNames: ["commandcode", "command-code"], webDomain: "commandcode.ai"
        ),
        ProviderDescriptor(
            // v1.23.0 Phase C-12: api-key collector — Prometheus throughput
            // metrics only (no quota/cost) ⇒ `.statusOnly` req/min · tok/min.
            kind: .groq, displayName: "Groq", category: .cloud,
            supportedSources: [.auto, .api],
            supportsQuota: false, supportsExactCost: false, supportsCredits: false,
            requiresHelperBackend: false,
            cliNames: ["groq"], webDomain: "groq.com"
        ),
        ProviderDescriptor(
            // v1.23.0 Phase C-13: api-key collector — Moonshot DEVELOPER API
            // platform USD balance (distinct from Kimi/Kimi K2 consumer chat).
            // Uncapped balance ⇒ `.credits`.
            kind: .moonshot, displayName: "Moonshot", category: .cloud,
            supportedSources: [.auto, .api],
            supportsQuota: false, supportsExactCost: false, supportsCredits: true,
            requiresHelperBackend: false,
            cliNames: ["moonshot"], webDomain: "moonshot.ai"
        ),
        ProviderDescriptor(
            // v1.23.0 Phase C-14: api-key collector — self-hosted LLM gateway
            // quota-stats aggregate (env LLM_PROXY_BASE_URL). `.statusOnly`
            // (min remaining-% + key/req/tok stats); aggregator category.
            kind: .llmProxy, displayName: "LLM Proxy", category: .aggregator,
            supportedSources: [.auto, .api],
            supportsQuota: false, supportsExactCost: false, supportsCredits: false,
            requiresHelperBackend: false,
            cliNames: ["llmproxy", "llm-proxy"], webDomain: nil
        ),
        ProviderDescriptor(
            // v1.23.0 Phase C-15: api-key collector — OpenAI ORG admin cost API
            // (sk-admin- key), month-to-date spend ⇒ `.statusOnly` exact cost.
            // Distinct from Codex (the OpenAI Codex CLI). cliNames empty so it
            // doesn't auto-detect local OpenAI CLI creds.
            kind: .openaiAdmin, displayName: "OpenAI Admin", category: .cloud,
            supportedSources: [.auto, .api],
            supportsQuota: false, supportsExactCost: true, supportsCredits: false,
            requiresHelperBackend: false,
            cliNames: [], webDomain: "platform.openai.com"
        ),
        ProviderDescriptor(
            // v1.23.0 Phase C-16: cookie collector — Oasis-Token cookie (NO
            // password login); 5-hour + weekly usage-left-rate windows ⇒
            // `.quota` percent gauges (like Claude/Codex).
            kind: .stepfun, displayName: "StepFun", category: .cloud,
            supportedSources: [.auto, .web],
            supportsQuota: true, supportsExactCost: false, supportsCredits: false,
            requiresHelperBackend: false,
            cliNames: ["stepfun"], webDomain: "stepfun.com"
        ),
        ProviderDescriptor(
            // v1.23.0 Phase C-17: cookie collector — tRPC/JSONL getCustomerData;
            // 4-hour + month usage windows ⇒ `.quota` percent gauges.
            kind: .t3chat, displayName: "T3 Chat", category: .cloud,
            supportedSources: [.auto, .web],
            supportsQuota: true, supportsExactCost: false, supportsCredits: false,
            requiresHelperBackend: false,
            cliNames: ["t3chat", "t3"], webDomain: "t3.chat"
        ),
        ProviderDescriptor(
            // v1.23.0 Phase C-18: cookie collector — Xiaomi MiMo token-plan
            // quota (used/limit) + monetary balance; `.quota` when a live plan
            // exists else `.statusOnly`. Requires serviceToken + userId cookies.
            kind: .mimo, displayName: "MiMo", category: .cloud,
            supportedSources: [.auto, .web],
            supportsQuota: true, supportsExactCost: false, supportsCredits: false,
            requiresHelperBackend: false,
            cliNames: ["mimo"], webDomain: "xiaomimimo.com"
        ),
        ProviderDescriptor(
            // v1.23.0 Phase C-19: AWS env-creds + SigV4 → Cost Explorer
            // month-to-date Bedrock spend ⇒ `.statusOnly` exact cost. Env-only
            // creds (CLI/DEVID-oriented); 12h cache (Cost Explorer bills/call).
            kind: .bedrock, displayName: "AWS Bedrock", category: .cloud,
            supportedSources: [.auto, .api],
            supportsQuota: false, supportsExactCost: true, supportsCredits: false,
            requiresHelperBackend: false,
            cliNames: [], webDomain: "console.aws.amazon.com"
        ),
        ProviderDescriptor(
            // v1.23.0 Phase C-20: cookie+CSRF Bailian console token-plan
            // subscription ⇒ `.quota`. Distinct from Alibaba (coding-plan).
            kind: .alibabaTokenPlan, displayName: "Alibaba Token Plan", category: .cloud,
            supportedSources: [.auto, .web],
            supportsQuota: true, supportsExactCost: false, supportsCredits: false,
            requiresHelperBackend: false,
            cliNames: [], webDomain: "bailian.console.aliyun.com"
        ),
        ProviderDescriptor(
            // v1.23.0 Phase C-21: Connect-RPC protobuf GetPlanStatus; daily +
            // weekly quota windows ⇒ `.quota`. 4-value Devin session (manual
            // JSON bundle / env); localStorage auto-read skipped.
            kind: .windsurf, displayName: "Windsurf", category: .ide,
            supportedSources: [.auto, .web],
            supportsQuota: true, supportsExactCost: false, supportsCredits: false,
            requiresHelperBackend: false,
            cliNames: ["windsurf"], webDomain: "windsurf.com"
        ),
        ProviderDescriptor(
            // v1.23.0 Phase C-22: cookie page-scrape; rolling/weekly/monthly
            // usage windows ⇒ `.quota` (+ Zen balance in status). Set
            // OPENCODEGO_WORKSPACE_ID (robust) else _server discovery (fragile).
            kind: .openCodeGo, displayName: "OpenCode Go", category: .cloud,
            supportedSources: [.auto, .web],
            supportsQuota: true, supportsExactCost: false, supportsCredits: false,
            requiresHelperBackend: false,
            cliNames: [], webDomain: "opencode.ai"
        ),
        ProviderDescriptor(
            // v1.23.0 Phase C-23: gRPC-web GetGrokCreditsConfig; usedPercent
            // window ⇒ `.quota` (.statusOnly fallback). Cookie / GROK_TOKEN env;
            // sandbox-safe web billing (NOT the MAS-blocked `grok agent` subprocess).
            kind: .grok, displayName: "Grok", category: .cloud,
            supportedSources: [.auto, .web],
            supportsQuota: true, supportsExactCost: false, supportsCredits: false,
            requiresHelperBackend: false,
            cliNames: ["grok"], webDomain: "grok.com"
        ),
        ProviderDescriptor(
            kind: .volcanoEngine, displayName: "Volcano Engine (豆包)", category: .cloud,
            supportedSources: [.auto, .web, .api],
            supportsQuota: true, requiresHelperBackend: true,
            cliNames: ["volcano", "doubao", "ark", "vecli"],
            webDomain: "console.volcengine.com"
        ),
        ProviderDescriptor(
            // v1.40.0: Poe developer-API points balance ⇒ `.credits`. Bearer
            // POE_API_KEY (or config apiKey). Balance-only port; upstream's
            // optional points_history chart has no consumer here.
            kind: .poe, displayName: "Poe", category: .cloud,
            supportedSources: [.auto, .api],
            supportsQuota: false, supportsExactCost: false, supportsCredits: true,
            requiresHelperBackend: false,
            cliNames: [], webDomain: "poe.com"
        ),
        ProviderDescriptor(
            // v1.40.0: CrossModel wallet balance (required /credits) + best-effort
            // /usage spend windows ⇒ `.credits`. Bearer CROSSMODEL_API_KEY;
            // optional CROSSMODEL_API_URL (HTTPS-or-loopback validated).
            kind: .crossModel, displayName: "CrossModel", category: .cloud,
            supportedSources: [.auto, .api],
            supportsQuota: false, supportsExactCost: false, supportsCredits: true,
            requiresHelperBackend: false,
            cliNames: [], webDomain: "crossmodel.ai"
        ),
        ProviderDescriptor(
            // v1.40.0: Chutes subscription_usage rolling-4h + monthly windows ⇒
            // `.quota` (.statusOnly fallback on schema drift). Bearer
            // CHUTES_API_KEY. Primary-shape port only (no /quotas fallback).
            kind: .chutes, displayName: "Chutes", category: .cloud,
            supportedSources: [.auto, .api],
            supportsQuota: true, supportsExactCost: false, supportsCredits: false,
            requiresHelperBackend: false,
            cliNames: [], webDomain: "chutes.ai"
        ),
        ProviderDescriptor(
            // v1.40.0: manual-cookie big_model_credits (total+shared additive) ⇒
            // `.quota` credits. Two hosts (qoder.com / qoder.com.cn); magic
            // Bx-V header. Cookie/QODER_COOKIE env.
            kind: .qoder, displayName: "Qoder", category: .cloud,
            supportedSources: [.auto, .web],
            supportsQuota: true, supportsExactCost: false, supportsCredits: false,
            requiresHelperBackend: false,
            cliNames: [], webDomain: "qoder.com"
        ),
        ProviderDescriptor(
            // v1.40.0: manual-cookie console.sakana.ai/billing HTML scrape ⇒
            // `.quota` 5-hour + weekly windows (+ best-effort PAYG credit).
            // Cookie/SAKANA_COOKIE env.
            kind: .sakana, displayName: "Sakana AI", category: .cloud,
            supportedSources: [.auto, .web],
            supportsQuota: true, supportsExactCost: false, supportsCredits: false,
            requiresHelperBackend: false,
            cliNames: [], webDomain: "console.sakana.ai"
        ),
        ProviderDescriptor(
            // v1.40.0: reads Zed editor's OWN Keychain credential (no user config)
            // ⇒ `.quota` (edit-predictions + billing cycle). DEVID-only at runtime
            // (ZedCollector.isAvailable is #if DEVID_BUILD) — the descriptor stays
            // present on all builds so the registry-coverage invariant holds.
            kind: .zed, displayName: "Zed", category: .cloud,
            supportedSources: [.auto],
            supportsQuota: true, supportsExactCost: false, supportsCredits: false,
            requiresHelperBackend: false,
            cliNames: ["zed"], webDomain: "zed.dev"
        ),
    ]
}

// MARK: - Cost Summary

/// Per-provider subscription utilization (API equivalent cost / subscription cost)
public struct SubscriptionUtilization: Sendable {
    public let provider: String
    public let plan: String
    public let apiEquivCost: Double      // 30-day API equivalent cost from token scanning
    public let subscriptionCost: Double  // Monthly subscription price
    public let utilizationPercent: Double // apiEquivCost / subscriptionCost * 100 (0 if sub cost is 0)
    public let valueMultiplier: String   // e.g. "23x" if utilization > 100%

    public init(provider: String, plan: String, apiEquivCost: Double, subscriptionCost: Double) {
        self.provider = provider
        self.plan = plan
        self.apiEquivCost = apiEquivCost
        self.subscriptionCost = subscriptionCost
        self.utilizationPercent = subscriptionCost > 0 ? (apiEquivCost / subscriptionCost * 100) : 0
        let multiplier = subscriptionCost > 0 ? apiEquivCost / subscriptionCost : 0
        self.valueMultiplier = multiplier >= 1.0 ? String(format: "%.0fx", multiplier) : ""
    }
}

/// Per-model cost detail for breakdown views
public struct ModelCostDetail: Sendable, Identifiable {
    public var id: String { model }
    public let model: String
    public let cost: Double
    public let inputTokens: Int
    public let outputTokens: Int
    public let cachedTokens: Int

    /// v1.9.4: "I/O tokens" only. Cached is kept as a separate field for
    /// detail views but excluded from the headline number for consistency
    /// with the Providers card and Cost Summary.
    public var totalTokens: Int { inputTokens + outputTokens }
}

public struct CostSummary: Sendable {
    public let todayTotal: Double
    public let todayByProvider: [(provider: String, cost: Double)]
    public let thirtyDayTotal: Double
    public let thirtyDayByProvider: [(provider: String, cost: Double)]
    /// True when costs come from precise JSONL log scanning rather than API estimates
    public let isPrecise: Bool
    /// Monthly subscription costs
    public let subscriptionTotal: Double
    public let subscriptionByProvider: [(provider: String, plan: String, monthlyCost: Double)]
    /// Grand total = subscriptionTotal + thirtyDayTotal
    public let grandTotal: Double
    /// Token totals from CostUsageScanner
    public let todayTokens: Int
    /// 1.68: today's tokens on each provider's card (I/O); `todayTokens` is
    /// their sum. Empty without a log scan.
    public let todayTokensByProvider: [String: Int]
    public let thirtyDayTokens: Int
    /// Subscription utilization (API equiv cost vs subscription cost)
    public let utilization: [SubscriptionUtilization]
    /// Per-model cost breakdown for 30-day period. Always this Mac's own
    /// scan: synced rows are not broken down here.
    public let costByModel: [ModelCostDetail]
    /// v1.57: some provider's 30-day figure above is larger than what this
    /// Mac's scan counted, so `costByModel`, which is this Mac's alone, does
    /// not add up to it and has to say whose it is. Usually because the
    /// figure is the account's and another device's usage is in it; also
    /// for a provider this Mac does not scan. Either way the figure is
    /// not all priced from this Mac's logs, so it is not called exact.
    public let thirtyDayIncludesOtherDevices: Bool
    /// v1.51: how much of the cost figure above the app could actually price.
    ///
    /// Defaults to `.unknown` on purpose. Every call site that does not set it
    /// is one whose composition we cannot see — the cloud-estimate path, tests,
    /// and the empty state — and for those the UI must say nothing rather than
    /// imply full coverage. See `CostCoverage`.
    public let coverage: CostCoverage
    /// v1.56: the same, for today's entries alone, so "Today" carries its own
    /// "≈". A borrowed rate somewhere in the last 30 days says nothing about
    /// today's figure. `.unknown` wherever `coverage` is.
    public let todayCoverage: CostCoverage

    public init(
        todayTotal: Double = 0,
        todayByProvider: [(provider: String, cost: Double)] = [],
        thirtyDayTotal: Double = 0,
        thirtyDayByProvider: [(provider: String, cost: Double)] = [],
        isPrecise: Bool = false,
        subscriptionTotal: Double = 0,
        subscriptionByProvider: [(provider: String, plan: String, monthlyCost: Double)] = [],
        grandTotal: Double = 0,
        todayTokens: Int = 0,
        todayTokensByProvider: [String: Int] = [:],
        thirtyDayTokens: Int = 0,
        utilization: [SubscriptionUtilization] = [],
        costByModel: [ModelCostDetail] = [],
        thirtyDayIncludesOtherDevices: Bool = false,
        coverage: CostCoverage = .unknown,
        todayCoverage: CostCoverage = .unknown
    ) {
        self.todayTotal = todayTotal
        self.todayByProvider = todayByProvider
        self.thirtyDayTotal = thirtyDayTotal
        self.thirtyDayByProvider = thirtyDayByProvider
        self.isPrecise = isPrecise
        self.subscriptionTotal = subscriptionTotal
        self.subscriptionByProvider = subscriptionByProvider
        self.grandTotal = grandTotal
        self.todayTokens = todayTokens
        self.todayTokensByProvider = todayTokensByProvider
        self.thirtyDayTokens = thirtyDayTokens
        self.utilization = utilization
        self.costByModel = costByModel
        self.thirtyDayIncludesOtherDevices = thirtyDayIncludesOtherDevices
        self.coverage = coverage
        self.todayCoverage = todayCoverage
    }

    /// v1.51 — what the badge above the cost card should say.
    ///
    /// `isPrecise` alone drove a two-state badge ("Exact" / "Estimated"), but it
    /// describes PROVENANCE — did we count this ourselves — while "Exact" makes
    /// a claim about ACCURACY. They come apart as soon as a model has no rate:
    /// a scan that priced 20% of its tokens is still a local scan, and the card
    /// called it Exact anyway, directly above the line now admitting it is 20%.
    ///
    /// Lives here rather than in the view so it can be tested. Two views render
    /// this badge (macOS `OverviewTab`, iOS `iOSOverviewTab`) and neither target
    /// has a test bundle.
    ///
    /// v1.56: a fourth state. A scan with no unpriced tokens but some priced at
    /// a borrowed rate said "Exact" above figures now marked "≈".
    ///
    /// v1.57: not "Exact" when a 30-day figure holds another device's synced
    /// cost (`thirtyDayIncludesOtherDevices`): how that part was priced is
    /// not in the synced rows, the composition the `.estimated` badge
    /// describes. "Partial" and "≈" still hold, for this Mac's part.
    public var fidelity: CostCoverage.Fidelity {
        guard isPrecise else { return .estimated }
        if coverage.shouldDisclose { return .partial }
        if coverage.hasApproximatePrices { return .approximate }
        return thirtyDayIncludesOtherDevices ? .estimated : .exact
    }

    /// v1.56: whether a figure for `provider` that sums this scan's days (the
    /// per-provider 30-day rows, and the API-equivalent cost of a
    /// subscription) carries "≈". Only a local scan can know; a server
    /// estimate never does.
    public func providerFigureIsApproximate(_ provider: String) -> Bool {
        isPrecise && coverage.approximateProviders.contains(provider)
    }

    /// v1.56: whether a "Cost Today" figure shown outside this card carries
    /// "≈". The Overview's top card shows the server's today total unless
    /// `completeRefresh` replaced it with `todayTotal`; only that local
    /// figure is known to include a borrowed rate, so `figure` must be it.
    public func todayFigureIsApproximate(_ figure: Double) -> Bool {
        todayCoverage.hasApproximatePrices && figure == todayTotal
    }
}

/// The one compact token count on every surface: "245K", "154.1K", "16.8M",
/// "8.6B".
///
/// There were seven copies with three precision rules, so one day read
/// "245.0K" in the app, "245K" in the widget and Siri, and "12K" on the cost
/// card. They all call this now: at most one decimal, none when it is zero,
/// and a value that rounds up to 1000 moves to the next suffix ("1M", not
/// "1000K").
///
/// The K/M/B suffixes stay in Japanese, Chinese and Korean: token counts are
/// quoted that way in their developer tools too ("200K context"), and the
/// provider dashboards users compare against do the same. Those languages' own
/// compact forms count in 万 and 億, which would put "15.4万" beside a dashboard
/// saying "154K". The number itself takes the display locale's separator.
///
/// Spanish is the exception. Its K and B read as English ("154,1K" is not how
/// Spanish writes a quantity, and a Spanish billion is 10^12), so it takes the
/// language's own compact form for the reader's region: "154,1 mil" and
/// "16,8 M" in Spain, "154.1 k" in Mexico, from CLDR, with the same rounding.
///
/// Except from a thousand millions up. CLDR writes those "1.2k M" and
/// "8.6k M" for Mexico, the US and most of Latin America, and switches between
/// "8600 M" and "12,3 mil M" in Spain; Spanish says "mil millones" and counts
/// them in millions. So they stay in millions, whole, with the region's
/// grouping and CLDR's own million abbreviation: "8600 M" and "12.300 M" in
/// Spain, "8,600 M" in Mexico. From 10^12 CLDR's "B" is the Spanish billón, and
/// is used as it is.
public enum TokenFormatter {
    /// Languages whose own compact number form is used instead of K/M/B.
    static let languagesWithOwnCompactForm: Set<String> = ["es"]

    public static func format(
        _ count: Int,
        locale: Locale = LocaleOverrideStore.shared.displayLocale
    ) -> String {
        guard count >= 1_000 else { return "\(count)" }
        if let language = locale.language.languageCode?.identifier,
           languagesWithOwnCompactForm.contains(language) {
            let compact = FloatingPointFormatStyle<Double>.number
                .notation(.compactName).precision(.fractionLength(0...1)).locale(locale)
            let millions = (Double(count) / 1e6).rounded()
            // From where one decimal of millions reaches 1000 ("1k M" in
            // Mexico) up to the billón.
            if Double(count) >= 999_950_000, millions < 1_000_000,
               let inMillions = inWholeMillions(millions, compact: compact, locale: locale) {
                return inMillions
            }
            return Double(count).formatted(compact)
        }
        let units: [(divisor: Double, suffix: String)] = [(1e3, "K"), (1e6, "M"), (1e9, "B")]
        var index = units.lastIndex { Double(count) >= $0.divisor } ?? 0
        var value = (Double(count) / units[index].divisor * 10).rounded() / 10
        if value >= 1_000, index + 1 < units.count {
            index += 1
            value = (Double(count) / units[index].divisor * 10).rounded() / 10
        }
        return value.formatted(.number.precision(.fractionLength(0...1)).locale(locale)) + units[index].suffix
    }

    /// `millions` written with the locale's grouping inside the locale's own
    /// compact form for one million ("1 M" becomes "8600 M" in Spain, "8,600 M"
    /// in Mexico), so the abbreviation and its spacing stay CLDR's. `nil` if
    /// that form does not contain the locale's "1".
    private static func inWholeMillions(
        _ millions: Double,
        compact: FloatingPointFormatStyle<Double>,
        locale: Locale
    ) -> String? {
        let oneMillion = Double(1_000_000).formatted(compact)
        guard let one = oneMillion.range(of: 1.formatted(.number.locale(locale))) else { return nil }
        return oneMillion.replacingCharacters(
            in: one, with: millions.formatted(.number.precision(.fractionLength(0)).locale(locale)))
    }
}
