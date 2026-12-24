# CLI Pulse Bar — Provider Support Matrix

## Architecture

Two data paths:

1. **Cloud/Backend** — `APIClient.providers()` → `provider_summary` RPC on Supabase.
2. **Local Mode** (macOS only) — two-phase:
   - **Provider-native collectors** run first for providers with local credentials. Real quota/credits/tier data.
   - **`LocalScanner`** runs second for process detection. Estimated usage only (`quota=nil`, `remaining=nil`).
   - Collector results override scanner summaries. Scanner sessions are always preserved.

## Auth Model

Codex, Claude, and Gemini collectors target **subscription-linked usage/quota endpoints** via local OAuth state:
- Codex: `~/.codex/auth.json` → `chatgpt.com/backend-api/wham/usage` (ChatGPT subscription). Read only: CLI Pulse never renews this sign-in or writes the file. An expired or refused one waits for Codex (`CollectorNotReadyReason.loginExpired`)
- Claude: `~/.claude/.credentials.json` → `api.anthropic.com/api/oauth/usage` (Claude subscription OAuth); the same token reads `api.anthropic.com/api/oauth/profile` at most every 6 hours for the plan's display label only (`ClaudePlanLabelCache`)
- Gemini: `~/.gemini/oauth_creds.json` → `cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota` (Gemini CLI subscription). Read only: a renewed token stays in memory. Antigravity's sign-in is not used: where Antigravity is used and nothing else gives limits, the Developer ID app shows what `agy usage --json` printed when the user last clicked "Read Antigravity's limits" (`AntigravityUsageReader`; no refresh starts it), and anywhere else the card says that they are not shown (`CollectorNotReadyReason.antigravityNotShown`)

These do **not** use developer API key billing.

## Implemented Local Collectors (16 providers)

| Provider | Collector | Strategy | Data Kind | isAvailable Condition | Confidence |
|---|---|---|---|---|---|
| **Codex** | `CodexCollector` | subscription OAuth → REST | `.quota` | `~/.codex/auth.json` has access_token | high |
| **Claude** | `ClaudeCollector` | subscription OAuth → REST | `.quota` | `~/.claude/.credentials.json` or `CODEXBAR_CLAUDE_OAUTH_TOKEN` | high |
| **Gemini** | `GeminiCollector` | subscription OAuth → REST | `.quota` | `~/.gemini/oauth_creds.json` has access_token, or `~/.gemini/antigravity-cli` exists (then only to show Antigravity's limits as last read, or to say why there are none) | high |
| **OpenRouter** | `OpenRouterCollector` | API token → REST | `.credits` | `config.apiKey` or `OPENROUTER_API_URL` env | high |
| **JetBrains AI** | `JetBrainsAICollector` | local XML file (no network) | `.quota` | `AIAssistantQuotaManager2.xml` exists | high |
| **Ollama** | `OllamaCollector` | local HTTP (no auth) | `.statusOnly` | always (server may be down) | high |
| **Warp** | `WarpCollector` | API token → GraphQL | `.quota` | `config.apiKey` or `WARP_API_KEY`/`WARP_TOKEN` | high |
| **z.ai** | `ZaiCollector` | API token → REST | `.quota` | `config.apiKey` or `Z_AI_API_KEY` | high |
| **Kilo** | `KiloCollector` | API token → tRPC batch | `.credits` | `config.apiKey` or `KILO_API_KEY` or `~/.local/share/kilo/auth.json` | high |
| **Copilot** | `CopilotCollector` | API token → REST | `.quota` | `config.apiKey` or `COPILOT_API_TOKEN` | high |
| **Cursor** | `CursorCollector` | cookie → REST | `.quota` | `config.manualCookieHeader` or `CURSOR_COOKIE` | medium (cookie-based) |
| **Kimi** | `KimiCollector` | JWT token → Connect RPC | `.quota` | `config.apiKey` or `config.manualCookieHeader` or `KIMI_AUTH_TOKEN` | medium (token-based) |
| **Alibaba** | `AlibabaCollector` | API token → REST (region routing) | `.quota` | `config.apiKey` or `ALIBABA_CODING_PLAN_API_KEY` | medium (region fallback) |
| **MiniMax** | `MiniMaxCollector` | API token → REST (global `api.minimax.io`, China mainland `api.minimaxi.com` when global rejects the key); cookie fallback | `.quota` | `config.apiKey` or `MINIMAX_API_KEY` or cookie | medium (API token: high; cookie: fragile) |
| **Augment** | `AugmentCollector` | cookie → REST | `.quota` | `config.manualCookieHeader` or `AUGMENT_COOKIE` | medium (cookie-based) |
| **Volcano Engine** | `VolcanoEngineCollector` | API token → REST (Ark) | `.quota` | `config.apiKey` or `ARK_API_KEY`/`VOLC_ACCESSKEY`/`VOLCANO_ENGINE_API_KEY` | medium (quota endpoint TBD) |

## Retired providers (1.57)

Not offered, not collected and not shown (`ProviderRoster.swift`). Their
`ProviderKind` cases stay so configs an older build saved and rows another
device uploaded still decode; saved accounts are left out when read, and the
app's first 1.57 launch writes the saved list back without them.

| Provider | Why | Code |
|---|---|---|
| **Crof** | The service shut down. | `CrofCollector` removed. |
| **Kimi K2** | Its collector read `kimi-k2.ai`, a relay whose operator CLI Pulse could not confirm (not Moonshot's API; the Kimi and Moonshot providers stay). | `KimiK2Collector` kept, unregistered. |
| **CrossModel** | A hosted relay whose operator CLI Pulse could not confirm. | `CrossModelCollector` kept, unregistered. |

Anyone whose saved key (or, with the account switched on, a key in an
environment variable the collector read) went to Kimi K2 or CrossModel sees a
one-time notice in the menu-bar popover. A running process that names Kimi K2
(Moonshot's model) counts as Kimi in the process scan (`LocalScanner`, and the
helpers' `SessionDetector` and `system_collector.py`).

## Providers Not Implemented Locally (8 providers)

| Provider | Classification | Reason |
|---|---|---|
| **Kiro** | locally feasible but fragile | Requires CLI PTY spawning (`kiro-cli chat --no-interactive "/usage"`), ANSI text stripping, regex parsing of progress bars and credit lines. CodexBar implements this but the PTY/ANSI path is fragile. |
| **Vertex AI** | locally feasible but heavy | Requires gcloud ADC + Cloud Monitoring timeSeries queries with complex metric filters. Auth is straightforward but the query construction is substantial. |
| **OpenCode** | locally feasible but fragile | Cookie-based + `_server` endpoint returns serialized JavaScript objects, not JSON. Requires regex parsing of opaque response format. |
| **Droid / Factory** | needs more research | Multi-layer auth fallback: stored bearer tokens, WorkOS refresh token minting, LevelDB local storage extraction, cookie chains across multiple domains. Too complex for a clean single-pass. |
| **Antigravity** | locally feasible but fragile | Its own sign-in is not used (see Gemini above). Local process probe: detect `language_server_macos` process, extract CSRF token from command line flags, discover listening ports via `lsof`, Connect RPC to internal protobuf endpoint. Internal protocol, no stability guarantees. |
| **Perplexity** | needs more research | No documented subscription quota API. Developer API key billing exists but subscription usage endpoint not confirmed. |
| **Amp** | needs more research | No documented local auth file, CLI usage command, or public usage API found in CodexBar reference. |
| **Synthetic** | N/A | Testing/development provider, not a real service. No collector needed. |

## Backend Contract

For providers without local collectors, the backend `provider_summary` RPC must return:

```json
{
  "provider": "ProviderName",
  "today_usage": 12000,
  "total_usage": 85000,
  "estimated_cost": 0.85,
  "quota": 200000,
  "remaining": 115000,
  "plan_type": "Free",
  "reset_time": "2026-04-03T00:00:00Z",
  "tiers": [{"name": "Default", "quota": 200000, "remaining": 115000, "reset_time": "..."}]
}
```

## Testing

```bash
cd CLIPulseCore && swift test
```

111 tests across 17 test suites, 0 failures.
