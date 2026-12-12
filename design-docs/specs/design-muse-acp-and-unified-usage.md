# Muse ACP Driver (`muse-acp`) and Unified Per-Vendor Subscription Usage

This document specifies the design, boundaries, data flow, validation rules, and verification contract for two coordinated additions to `crates/ai-agents/noko-ai-agents` and its downstream workspace consumers:

1. **First-Class `muse-acp` AI Agent Driver (`Vendor::MuseAcp`)** — built on the existing host-confined ACP v1 external driver (`src/driver/acp_external/`) invoking `muse acp [--provider <PROVIDER>] [--model <MODEL>] [--no-session-log]`, wired into vendor discovery, capabilities, readiness checks, execution routing, and downstream workflow/adapter/catalog/composition enums.
2. **Unified Per-Vendor Subscription Usage Interface (`src/utilities/usage/`)** — a single dyn-compatible Rust trait (`SubscriptionUsageProvider`) and normalized snapshot model (`SubscriptionUsage` / `RateLimitSnapshot`) implemented across Claude, Codex, Gemini/Antigravity, Kiro, and Muse (`muse usage --json`), aligned with the read-only reference semantics in `/Users/taco/gits/tacogips/ai-usage-gauge/crates/ai-usage-core/src/rate_limits/{mod,claude,codex,gemini,kiro,muse}.rs` under Noko's strict `#![forbid(unsafe_code)]`, zero-`std::env`, bounded-I/O, and `< 1000`-line file rules.

---

## 1. Baseline & Scope Boundaries

### 1.1 Existing Baseline Checked
- `design-docs/specs/design-aiagents-acp.md` specifies `noko-ai-agents`, the shared external ACP driver (`D30` Kiro ACP, `D34` OpenCode ACP, Cursor ACP), and the prior stdio-only `utilities::usage` module (Claude Code and Codex only).
- `design-docs/specs/command.md` specifies `noko-ai-agents` subcommands and `NOKO_*` environment variables.
- Neither document previously covered `muse-acp` or a unified multi-vendor subscription usage trait covering Claude, Codex, Gemini/Antigravity, Kiro, and Muse. This document extends that baseline without altering prior Kiro/OpenCode/Cursor/pi decisions.

### 1.2 Explicit Non-Goals (Scope Containment)
- No persistent on-disk rate-limit cache store, background polling service, or GUI/TUI chart widget work (not requested in intake).
- No modification of the read-only reference repository `/Users/taco/gits/tacogips/ai-usage-gauge`.
- No uncached third-party crate dependencies (no `reqwest`, `portable-pty`, `async-trait`, or `libc` unsafe wrappers).
- No modification of protected files (`.gitleaks.toml`, `testdata/audit/signoff.toml`) and no `git push`.

---

## 2. Part 1: Muse ACP AI Agent Driver (`muse-acp`)

### 2.1 Vendor Identity and Capabilities
Add `Vendor::MuseAcp` to `crates/ai-agents/noko-ai-agents/src/core/vendor.rs` (extending `Vendor::ALL` from 13 to 14):

| Property | Value |
|---|---|
| Variant / canonical string | `Vendor::MuseAcp` / `"muse-acp"` |
| `default_executable()` | `Some("muse")` |
| `is_cli()` | `true` |
| `supports_mcp()` | `false` |
| `supports_models()` | `false` |
| `supports_usage()` | `true` |
| `supports_transcription()` | `false` |
| `default_api_key_env()` | `None` |
| Executable override env (`env.rs`) | `NOKO_MUSE_AGENT_EXECUTABLE` (fallback: `"muse"`) |
| Standalone CLI confined launcher env | `NOKO_MUSE_ACP_CONFINED_LAUNCHER`, `NOKO_MUSE_ACP_WORKING_DIR` |
| Catalog default model placeholder | `"muse"` (`ExecutionBackend::MuseAcp.acp_default_model()`) |

### 2.2 Driver Architecture (`src/driver/acp_external/`)
Because `crates/ai-agents/noko-ai-agents/src/driver/acp_external/mod.rs` is already ~758 lines, Muse-specific option validation, argv construction, and model-grant checks MUST live in a dedicated submodule `crates/ai-agents/noko-ai-agents/src/driver/acp_external/muse.rs` (paralleling `opencode.rs`), keeping every `.rs` file strictly `< 1000` lines.

- **`AcpBackend::Muse`**: Added alongside `Cursor`, `Kiro`, and `OpenCode`. Paired strictly with `Vendor::MuseAcp` in `ConfinedAcpExecutor::open_session`.
- **Host Confinement & Dispatch**:
  - `ConfinedAcpExecutor::new(AcpBackend::Muse, launcher, cwd, clock)` requires absolute `launcher` and `cwd`.
  - Optional catalog-grant enforcement via `ConfinedAcpExecutor::with_muse_allowed_model(model: String)` (same pattern as `with_opencode_allowed_model`, admitting either the `"muse"` default placeholder or the host-granted model).
  - `MultiVendorExecutor` adds `muse_acp: Option<ConfinedAcpExecutor>` and `with_muse_acp_launcher(...)`, propagates `acp_session_token_limit`, and fails closed with `AgentError::InvalidParams("Muse ACP confinement not configured")` when absent.
  - `ParityOverrides` (`src/parity_overrides.rs`) adds `muse: Option<LauncherOverride>` and `pub fn muse(&self)` validated under the same parity-mode and absolute-path rules.
- **Launch Arguments & Validation (`acp_external/muse.rs`)**:
  - Fixed subcommand prefix: `["acp"]`.
  - Leading `["--sandbox", "read-only" | "workspace-write"]` is parsed and stripped by `acp_external/mod.rs` identically to Cursor/Kiro/OpenCode (requiring `self.seatbelt_profile.is_some()` and enforcing `accepts_readonly_preset` on read-only).
  - Remaining `config.arguments` for `AcpBackend::Muse` accept ONLY this strict allowlist (any unknown flag, positional arg, duplicate flag, empty value, NUL byte, ASCII control character, leading `-` value, or value `> 256` bytes fails closed with `AgentError::InvalidParams`):
    1. `--provider <PROVIDER>`: strictly allowlisted to `echo | meta | local` (matching Muse Code 1.4.25 `muse acp --help`). May alternatively be supplied via `config.provider_name` (Muse only); supplying both `config.provider_name` and `--provider` in `config.arguments` fails closed.
    2. `--model <MODEL>` and `config.model` (Unified Startup Model Resolution): BOTH input channels pass through one canonical `resolve_startup_model(config_model, arg_model, allowed_model)` step with identical placeholder semantics before spawn:
       - Validate any supplied model string from either channel (`1..=256` bytes, trimmed non-empty, no NUL or ASCII control characters, not starting with `-`).
       - Classify each channel into `ModelSelection::AgentDefault` when equal to the reserved catalog placeholder `"muse"`, or `ModelSelection::Concrete(id)` otherwise.
       - Reconcile channels: `(None, None)` -> `AgentDefault`; a single channel -> that selection; both channels present and equal -> that selection; any mismatch (including two distinct concrete IDs OR one concrete ID paired with `"muse"`) -> fail closed with `AgentError::InvalidParams("conflicting Muse ACP model options")`.
       - Enforce host model grant BEFORE spawn: `AgentDefault` is always admitted; `Concrete(id)` requires `Some(id) == allowed_model` whenever a host grant is configured, else fail closed with `AgentError::InvalidParams("Muse ACP model is not granted")`.
       - Emit `--model <id>` on argv and send ACP `session/set_model` (when `session/new` / `session/load` advertises `models`) ONLY for `ModelSelection::Concrete(id)`. The reserved `"muse"` sentinel NEVER becomes a literal `--model muse` argument or `session/set_model` target.
    3. `--no-session-log`: boolean flag selecting memory-only Muse sessions. Combining `--no-session-log` with `config.vendor_session_id.is_some()` or `config.session_reuse == true` fails closed with `AgentError::InvalidParams`.
  - Canonical emitted argv order: `["acp"]`, then optional `["--provider", <p>]`, then optional `["--model", <m>]`, then optional `["--no-session-log"]`.
  - Never emit `--disable-sandbox` or `--trust-workspace`.
- **Environment Isolation**: Spawns with `EnvMap::new()` and empty `ChildEnvironment::new()`. Any non-empty `config.extra_env` is rejected with `AgentError::InvalidParams` (the trusted host launcher owns Muse runtime environment and confinement).
- **ACP Handshake, Model Selection, Streaming, Permissions, Resume, and Teardown**:
  - `setup::establish` performs ACP v1 `initialize` -> `session/new` (or `session/load` when `vendor_session_id` is set, `--no-session-log` is absent, and `agentCapabilities.loadSession == true`, failing closed with `RESUME_REFUSED_LOAD_SESSION` otherwise).
  - If `request.model` is non-placeholder (`!= "muse"`) and `session/new` / `session/load` advertises a `models` object, `setup::establish` calls `session/set_model`.
  - Streaming (`agent_message_chunk`), permission mediation (`Handler` + `ToolPolicyPreset::ShellReadonly` requiring a read-only Seatbelt profile), monotonic cumulative token accounting + `token_limit`, `HandoffRegistrar`, cancellation (`session/cancel` + process-group `SIGTERM -> grace -> SIGKILL`), and bounds (`1 MiB` frame limit, `4 MiB` text limit, `120s` setup timeout) reuse the shared `acp_external` engine unchanged.

### 2.3 Cross-Crate Wiring Matrix
Every workspace crate matching on `Vendor`, `AcpBackend`, `ExecutionBackend`, `Backend`, `AgentBackend`, `SdkWorkerKind`, `SelectedVendor`, or `HarnessId` must handle `MuseAcp`:

| Crate / Location | Wiring Requirement |
|---|---|
| `crates/ai-agents/noko-ai-agents` | `Vendor::MuseAcp`, `AcpBackend::Muse`, `acp_external/muse.rs`, `MultiVendorExecutor::with_muse_acp_launcher`, `env.rs`, `policy/presets.rs`, `parity_overrides.rs`, `cli/{mod.rs, client.rs}` |
| `crates/core/noko-workflow` | `instance::Backend::MuseAcpAgent` (`"muse-acp-agent"`, alias `"museAcpAgent"`, `cli() == true`), `model/backend_policy.rs` canonical sort key, `validate/payload_semantics.rs` (`ToolPreset::ShellReadonly` only) |
| `crates/services/noko-modelcatalog` | `ExecutionBackend::MuseAcp` (`"muse-acp"`, `acp_default_model() == Some("muse")`, `ALL` length 13), `manifest.rs` default model + `ProviderKind::AcpAgent { launcher: None }`, `instance.rs` admission |
| `crates/services/noko-adapter` | `AgentBackend::MuseAcp` (`"museAcpAgent"`, label `"Muse ACP"`, `resumes_vendor_session() == true`), `agent_routes.rs` mapping & effort rejection, `vendor_options.rs` `--sandbox` mapping, `rendering.rs` system-prompt folding |
| `crates/services/noko-server` | `sdk_worker::{mod.rs, config.rs, transport.rs}`: `SdkWorkerKind::Muse` + `SdkWorkerGrant::muse_acp(...)` wired to `AcpBackend::Muse` / `Vendor::MuseAcp` |
| `crates/app/noko-app-core` | `vendor_select::SelectedVendor::MuseAcp` (`"muse" \| "muse-acp"`, auto-select `"muse"`) |
| `crates/tui/noko-tui` | `delegator::HarnessId::Muse` |
| `crates/services/noko-orchestrator` | `send.rs`: `"muse-acp" => Backend::MuseAcpAgent` |
| `src/composition/` | `providers.rs`, `grants.rs` (`muse_grant`), `execution/host.rs`, `serve/acp_registry.rs`, `bots.rs`, `drones/{worker.rs, readonly.rs}` |
| `crates/tooling/noko-formal-harness` & `formal/` | Add `museAcp` to `formal/NokoSpec/Agents/AgentDriverPolicy.lean`, `formal/Oracle/Groups/AgentsProtocol/{AgentDriverPolicy,Codecs/AgentDriverPolicy}.lean`, and `crates/tooling/noko-formal-harness/src/{adapters,gen}/agents_protocol/agent_driver_policy.rs`; update `supportsUsage` in sync with `Vendor::supports_usage()` (`true` for `claudeCode`, `codex`, `antigravity`, `gemini`, `kiroAcp`, `museAcp`); regenerate ONLY `testdata/formal/Agents.AgentDriverPolicy.jsonl` and its sidecar `testdata/formal/Agents.AgentDriverPolicy.manifest.json` from the rebuilt Lean oracle (never hand-editing hashes or regenerating unrelated modules) |

---

## 3. Part 2: Unified Per-Vendor Subscription Usage Interface

### 3.1 Capability Table (`Vendor::supports_usage`)
Subscription usage support is expanded from `{ClaudeCode, Codex}` to:
- `Vendor::ClaudeCode` (Claude)
- `Vendor::Codex` (Codex)
- `Vendor::Antigravity` and `Vendor::Gemini` (Gemini/Antigravity quota via `agy` status-line schema; note `Vendor::Gemini` retains `is_cli() == false` and `default_executable() == None` so API readiness/models/transcription semantics remain unchanged, while its usage provider resolves `NOKO_ANTIGRAVITY_AGENT_EXECUTABLE` / `"agy"`)
- `Vendor::KiroAcp` (Kiro via `kiro-cli`)
- `Vendor::MuseAcp` (Muse via `muse usage --json`)

All other vendors (`Cursor`, `CursorAcp`, `OpenCodeAcp`, `PiRpc`, `CursorApi`, `OpenAi`, `Anthropic`, `OpenRouter`) return `supports_usage() == false` and fail closed with `AgentError::UnsupportedCapability { code: -32040, .. }` / `UsageErrorCode::UnsupportedVendor`.

### 3.2 Module Layout (`crates/ai-agents/noko-ai-agents/src/utilities/usage/`)
Split into focused, `< 1000`-line modules:
- `mod.rs` — public types (`SubscriptionUsage`, `RateLimitSnapshot`, `UsageWindow`, `UsageWindowKind`, `UsageCredits`, `CreditUnit`, `UsageStatus`, `UsageSource`, `UsageErrorCode`, `UsageFetchError`), traits (`SubscriptionUsageProvider`, `UsageCommandRunner`, `UsageFileReader`), `UsageContext`, `UsageRegistry`, backward-compatible `subscription_usage(...)` function, and shared timestamp/window normalization helpers.
- `runner.rs` — safe zero-`unsafe` default implementations of `UsageCommandRunner` (built on `driver::proc::spawn_piped_group` + immediate `UsageChildGuard` process-group drop guard matching `driver/proc/spawn.rs:17-47` + `terminate_process_group` with `0700` temp working dir, `NO_COLOR=1`, 64 KiB cap per stream, optional live status-file watch under one shared deadline, and guaranteed process-group cleanup on normal exit, early status-file capture, explicit cancellation, timeout, output overflow, and future drop) and `UsageFileReader` (bounded `<= 1 MiB` reads, bounded directory scan, macOS Keychain command helper via `UsageCommandRunner`).
- `claude.rs` — `ClaudeUsageProvider` (CLI stdio `control_request: get_usage` AND `ai-usage-gauge`-aligned OAuth API fetcher + parser).
- `codex.rs` — `CodexUsageProvider` (`codex app-server` `account/rateLimits/read` AND `ai-usage-gauge`-aligned WHAM API fetcher + bounded reverse-scan `sessions/**/*.jsonl` fallback).
- `gemini.rs` — `GeminiUsageProvider` (`ai-usage-gauge`-aligned Antigravity `agy` status-line parser + injected command probe).
- `kiro.rs` — `KiroUsageProvider` (`ai-usage-gauge`-aligned `kiro-cli chat [--v2] --no-interactive /usage` runner, pure-Rust ANSI stripper, text parser, error classifier).
- `muse.rs` — `MuseUsageProvider` (`ai-usage-gauge`-aligned `muse usage --json` runner, JSON parser including `server_sent_no_usage`, error classifier).

### 3.3 Normalized Data Model
Export `pub type RateLimitSnapshot = SubscriptionUsage;` so both names refer to the exact same normalized struct while preserving backward compatibility for existing `SubscriptionUsage` callers.

```rust
pub type RateLimitSnapshot = SubscriptionUsage;

pub struct SubscriptionUsage {
    pub vendor: Vendor,
    pub plan_tier: Option<String>,
    pub status: UsageStatus,            // Available | LimitHit | Stale | Unauthorized | Unavailable
    pub limit_hit: bool,
    pub next_reset_at: Option<String>,
    pub windows: Vec<UsageWindow>,
    pub credits: Option<UsageCredits>,
    pub source: UsageSource,            // CliJson | CliStdio | CliText | OAuthApi | SessionFallback | Fixture
    pub captured_at: chrono::DateTime<chrono::Utc>,
    pub error_code: Option<UsageErrorCode>,
}
```

- **`UsageWindow`**:
  - `kind: UsageWindowKind` (`FiveHour`, `Weekly`, `BillingCycle`, `Other(u64)`)
  - `minutes: u64` (`300` for 5h, `10_080` for weekly, `0` for credit billing cycle)
  - `window_seconds: u64` (`18_000`, `604_800`, or `minutes * 60`)
  - `utilization_pct: f64` (validated finite and `>= 0.0`)
  - `remaining_pct: f64` (`(100.0 - utilization_pct).clamp(0.0, 100.0)`)
  - `used: Option<f64>` (quantitative usage when available, e.g., Kiro credits)
  - `limit: Option<f64>` (quantitative cap when available, e.g., Kiro credits)
  - `resets_at: Option<String>` (RFC3339 or preserved vendor reset timestamp)
  - `limit_hit: bool` (`utilization_pct >= 100.0` unless explicitly provided by vendor)
- **`UsageCredits`**: `unit: CreditUnit (Usd | Credits)`, `enabled: bool`, `unlimited: bool`, `used: Option<f64>`, `limit: Option<f64>`, `balance: Option<f64>`, `used_percent: Option<f64>`, `resets_at: Option<String>`.
- **`UsageStatus`**: serializes as `snake_case` (`"available"`, `"limit_hit"`, `"stale"`, `"unauthorized"`, `"unavailable"`), implementing `Display` and `as_str()` so existing CLI JSON output (`"available"` / `"limit_hit"`) remains unchanged.
- **`UsageErrorCode`**: `CliMissing`, `CredentialsMissing`, `CredentialsUnreadable`, `TokenExpired`, `Unauthorized`, `RateLimited`, `HttpError`, `NetworkError`, `Timeout`, `InvalidResponse`, `UnsupportedVendor`, `Cancelled`.

### 3.4 Unified Trait and Explicit Dependency Injection (`Zero std::env`)
```rust
pub trait SubscriptionUsageProvider: Send + Sync {
    fn vendor(&self) -> Vendor;
    fn fetch<'a>(
        &'a self,
        ctx: &'a UsageContext,
        cancel: CancellationToken,
    ) -> BoxFuture<'a, Result<SubscriptionUsage, UsageFetchError>>;
}
```

`UsageContext` injects EVERY external boundary explicitly (no `std::env` calls anywhere in library code, passing `noko-archtest` `EnvIsolation`):
- `env: EnvMap` — resolves `PATH`, `HOME`, `CLAUDE_CONFIG_DIR`, `CODEX_HOME`, and `NOKO_*_AGENT_EXECUTABLE` overrides without ambient environment access.
- `executable_override: Option<String>` — optional per-call executable path override.
- `clock: Arc<dyn noko_clock::Clock>` — provides `now() -> DateTime<Utc>` for `captured_at`, token-expiry checks, and relative reset-time offsets, plus deterministic sleeps/timeouts via `FakeClock` in tests.
- `http: Arc<dyn StreamingHttpTransport>` — reuses `HttpxTransport` (`RedirectPolicy::RefuseRedirects`, `Destination::Public`, bounded `1 MiB` response body, cancellation-aware) for Claude OAuth and Codex WHAM HTTP fetches; tests inject mock transports.
- `commands: Arc<dyn UsageCommandRunner>` — bounded subprocess seam (`UsageCommandSpec { executable, args, cwd, env, timeout, max_output_bytes, watch_status_file: Option<PathBuf> }` -> `UsageCommandOutput { success, exit_code, stdout, stderr, status_file: Option<Vec<u8>> }`); tests inject deterministic mock command runners.
  - **Process-Group Custody & Drop-Safe Cleanup**: Immediately after `driver::proc::spawn_piped_group` returns `(child, pgid)`, the default runner wraps `(child, pgid)` in an armed `UsageChildGuard` (identical zero-`unsafe` drop-guard pattern to `StreamingChild` in `driver/proc/spawn.rs:17-47`). On explicit cancellation, runner timeout, status-file early completion, or `> 64 KiB` output overflow, the async path runs `terminate_process_group(pgid, kill_grace, clock)` -> `child.kill()` -> `child.wait()` and disarms the guard only after reaping. If an outer caller drops the future early before cancelling the token (for example `src/composition/mesh.rs`'s 10s `tokio::time::timeout` wrapping the 15s runner timeout), `impl Drop for UsageChildGuard` immediately signals the entire process group via `#[cfg(unix)] rustix::process::kill_process_group(pid, rustix::process::Signal::KILL)` and `child.start_kill()`, guaranteeing same-group descendants are terminated without requiring another async poll. All usage subprocesses (including `ClaudeUsageProvider` `LineExchange` and `CodexUsageProvider` `appserver::read_rate_limits`) enforce armed process-group drop custody.
- `files: Arc<dyn UsageFileReader>` — bounded file/directory seam (`read_bounded(path, max_bytes)`, `list_jsonl_by_mtime_desc(dir, max_files)`, `read_claude_credentials(claude_dir, env, commands, cancel)`); tests inject in-memory fixtures so tests never touch real user credentials or home directories.
- `timeout: Duration` (default `15s`, clamped `1..=120s`).
- `allow_macos_keychain: bool` (default `false`; opt-in at composition roots only so tests and sandboxed runs never invoke `/usr/bin/security`).
- `claude_strategy: ClaudeUsageStrategy` (`CliStdio` | `OAuthApi`) and `codex_strategy: CodexUsageStrategy` (`AppServerStdio` | `WhamApiWithFallback`).

### 3.5 Per-Vendor Fetcher Semantics (Aligned with `ai-usage-gauge`)

1. **Muse (`muse.rs`, `Vendor::MuseAcp`)**:
   - Invokes `<muse> usage --json` via `UsageCommandRunner` in a `0700` isolated temp working dir with `NO_COLOR=1`, explicit `EnvMap`, 64 KiB per-stream output cap, and `ctx.timeout`.
   - Parses root JSON object:
     - Present `allowance`: extracts `plan_tier` (`tier | planType | plan_type`), `captured_at` (`observedAtMs | observed_at_ms | observedAt | observed_at` handling epoch ms `>= 1e12`, epoch sec `< 1e12`, or RFC3339, defaulting to `clock.now()`), `FiveHour` window (`window | fiveHour | five_hour`, default 300m / 18,000s, `usedPercent | used_percent`, `windowDurationMins | window_duration_mins`, `resetsAtMs | resets_at_ms | resetsAt | resets_at`), and `Weekly` window (`weekly`, default 10,080m / 604,800s). Rejects non-finite/negative percentages or empty window lists as `InvalidResponse`.
     - Absent `allowance`: inspects lowercase `reason`:
       - `"server_sent_no_usage"` -> valid `Available` snapshot with `FiveHour` (300m, `0.0%` used, `100.0%` remaining, `resets_at: None`) and `Weekly` (10,080m, `0.0%` used, `100.0%` remaining, `resets_at: None`).
       - `"not_logged_in" | "api_key" | "no_allowance"` -> `CredentialsMissing`.
       - `"unauthorized" | "token_expired"` -> `Unauthorized`.
       - Else -> `classify_error(stdout + "\n" + stderr)` (`CredentialsMissing`, `Unauthorized`, `RateLimited`, `InvalidResponse`).
   - `source: UsageSource::CliJson`.

2. **Claude (`claude.rs`, `Vendor::ClaudeCode`)**:
   - **`CliStdio` strategy** (default for backward-compatible `subscription_usage(...)` to preserve Noko's existing zero-credential-read CLI contract): sends `control_request: get_usage` over `LineExchange` and normalizes returned windows (`source: UsageSource::CliStdio`).
   - **`OAuthApi` strategy** (aligned with `ai-usage-gauge/claude.rs`): loads credentials via injected `UsageFileReader::read_claude_credentials` (`<CLAUDE_CONFIG_DIR|HOME/.claude>/.credentials.json`, checking macOS Keychain via injected `UsageCommandRunner` only when `ctx.allow_macos_keychain == true`), parses `claudeAiOauth.{accessToken, expiresAt, subscriptionType}`, rejects empty token (`CredentialsUnreadable`) or `expires_at <= now_ms` (`TokenExpired`), calls `GET https://api.anthropic.com/api/oauth/usage` via `ctx.http` (`Destination::Public`, redirects refused, `1 MiB` cap) with redacted `Authorization: Bearer <token>` and `anthropic-beta: oauth-2025-04-20`, parses `five_hour` (18,000s), `seven_day` (604,800s), and `extra_usage` (`CreditUnit::Usd`, `used_credits / 100.0`, `monthly_limit / 100.0`, `utilization`) (`source: UsageSource::OAuthApi`).

3. **Codex (`codex.rs`, `Vendor::Codex`)**:
   - **`AppServerStdio` strategy** (default for backward-compatible `subscription_usage(...)`): executes `codex app-server` `account/rateLimits/read` via `driver::codex::appserver::read_rate_limits` and normalizes windows (`source: UsageSource::CliStdio`).
   - **`WhamApiWithFallback` strategy** (aligned with `ai-usage-gauge/codex.rs`): reads `<CODEX_HOME|HOME/.codex>/auth.json` via `ctx.files` (`tokens.{access_token, account_id}`), calls `GET https://chatgpt.com/backend-api/wham/usage` via `ctx.http` (`Destination::Public`, redirects refused, `1 MiB` cap) with redacted `Authorization: Bearer <token>` and `chatgpt-account-id`, parses `rate_limit.{primary_window, secondary_window}`, `plan_type`, and `credits` (`CreditUnit::Credits`, `has_credits`, `unlimited`, `balance`). On live API failure (when not cancelled), optionally falls back to bounded reverse-line scan of up to 10 newest `<CODEX_HOME>/sessions/**/*.jsonl` files (capped per-file read, looking for `type == "event_msg"`, `payload.type == "token_count"`, `payload.rate_limits`) returning `source: UsageSource::SessionFallback` with `status: UsageStatus::Stale` (discarding windows whose `resets_at <= now`).

4. **Gemini / Antigravity (`gemini.rs`, `Vendor::Antigravity` & `Vendor::Gemini`)**:
   - **Live Status-File Lifecycle Under One Shared Deadline**: Invokes `<agy>` via `UsageCommandRunner` with `watch_status_file: Some(cwd.join("status.json"))` inside a `0700` temp working dir, `--settings '{"statusLine":{"type":"command","command":"umask 077; /bin/cat > status.tmp && /bin/mv -f status.tmp status.json"}}'`, `TERM=xterm-256color`, `NO_COLOR=1`, explicit `EnvMap`, and 64 KiB per-stream pipe draining. While the child stays alive, the default runner polls `status.json` every `50ms` via `ctx.clock.sleep(...)` using `ctx.files.read_bounded(&status_path, 1_048_576)` under the single shared deadline `ctx.timeout` and `cancel.cancelled()`:
     1. As soon as `status.json` exists and parses into a valid Antigravity `SubscriptionUsage` (`parse_gemini_status_json` returns `Ok`), stop waiting before child exit, close child `stdin` (writing `0x04` EOT if piped), wait up to `250ms` (bounded by remaining deadline) for voluntary exit, run process-group teardown (`terminate_process_group` + `kill` + `wait`) to reap the child and any descendants, and return the snapshot immediately.
     2. If the child exits before a valid `status.json` was polled, inspect `status.json` one final time (handling fast-exiting producers), else fall back to parsing non-empty `stdout` JSON (preserving mock-stdout fixtures); if neither yields valid quota JSON, return `UsageErrorCode::InvalidResponse`.
     3. On deadline expiry, cancellation, or outer future drop, terminate and reap the entire process group via `UsageChildGuard` and return `UsageErrorCode::Timeout` / `UsageErrorCode::Cancelled`.
   - **Supported Launch Mode & Terminal Boundary**: Default in-library execution uses safe zero-`unsafe` pipes (`driver::proc::spawn_piped_group`) and honors `NOKO_ANTIGRAVITY_AGENT_EXECUTABLE` / `executable_override`. Because `#![forbid(unsafe_code)]` forbids raw `libc` PTY syscalls and `portable-pty` is not an offline-locked workspace crate, `noko-ai-agents` does not allocate a PTY itself; when an installed `agy` build requires a TTY to trigger `statusLine`, the supported host-owned terminal boundary is either (a) a composition-root-injected `UsageCommandRunner` on `UsageContext`, or (b) an operator-configured PTY wrapper executable supplied via `NOKO_ANTIGRAVITY_AGENT_EXECUTABLE` / `executable_override` (selected automatically by the default `subscription_usage(...)` entrypoint with zero `unsafe`).
   - Pure-Rust parser `parse_gemini_status_json(value, now)` validates `product == "antigravity"`, extracts `plan_tier`, parses `quota["gemini-5h"]` (18,000s) and `quota["gemini-weekly"]` (604,800s), skips entries where `disabled == true`, validates `remaining_fraction in 0.0..=1.0`, computes `utilization_pct = (1.0 - remaining_fraction) * 100.0`, parses `reset_time` (RFC3339) or `reset_in_seconds` relative to `clock.now()`, and rejects empty window sets as `InvalidResponse` (`source: UsageSource::CliJson`).

5. **Kiro (`kiro.rs`, `Vendor::KiroAcp`)**:
   - Invokes `<kiro-cli> chat --v2 --no-interactive /usage` via `UsageCommandRunner` in a `0700` temp working dir with `NO_COLOR=1` and 64 KiB output cap. If non-zero exit and ANSI-stripped output references `--v2` with `unexpected argument | unrecognized | unknown option | unknown argument`, retries once without `--v2`.
   - Pure-Rust `strip_ansi` strips CSI/OSC sequences and normalizes `\r\n`.
   - Parses `Estimated usage | ... | <plan> ... resets on YYYY-MM-DD`, primary `Credits (<used> of <limit> covered in plan)[, <pct>%]`, or fallback `Trial credits: <used>/<limit>` / `Bonus credits: <used>/<limit>`.
   - **Credit & Billing-Cycle Window Normalization (Including Zero-Capacity `0/0`)**:
     - Always preserves exact observed reference credit values in `credits: Some(UsageCredits { unit: CreditUnit::Credits, enabled: true, unlimited: false, used: Some(used), limit: Some(limit), balance: Some((limit - used).max(0.0)), used_percent: percent.or_else(|| (limit > 0.0).then_some(used / limit * 100.0)), resets_at })`.
     - Populates one finite `UsageWindowKind::BillingCycle` window (`minutes: 0`, `window_seconds: 0`, `used: Some(used)`, `limit: Some(limit)`, `resets_at`) by checking zero capacity FIRST, before branching on percentage presence:
       1. Zero known credit capacity (`limit == 0.0`, whether an explicit percentage is present or absent — covering both `Credits (0 of 0 covered in plan), 0%` and `Trial credits: 0/0`): validate any explicit `percent` is finite and `>= 0.0` (preserving `credits.used_percent == Some(pct)` when explicit, or `None` when absent, along with observed `credits.{used, limit, balance}`), never divide by zero, and never advertise positive remaining quota. Set `utilization_pct = 100.0`, `remaining_pct = 0.0`, `limit_hit = true`, and top-level `SubscriptionUsage { status: UsageStatus::LimitHit, limit_hit: true, .. }`, guaranteeing both the snapshot remainder (`remaining_pct == 0.0`) and `src/composition/mesh.rs` `SubscriptionQuotaProbe` -> `headroom_from_windows` (`remaining_ratio == 0.0`, `rate_limited == true`) report strictly zero headroom.
       2. Positive capacity with explicit percentage (`limit > 0.0 && percent == Some(pct)`): validate `pct` is finite and `>= 0.0`; `utilization_pct = pct`, `remaining_pct = (100.0 - pct).clamp(0.0, 100.0)`, `limit_hit = pct >= 100.0`.
       3. Positive capacity without explicit percentage (`limit > 0.0 && percent.is_none()`): measured ratio `pct = (used / limit) * 100.0`; `utilization_pct = pct`, `remaining_pct = (100.0 - pct).clamp(0.0, 100.0)`, `limit_hit = pct >= 100.0`.
     - `source: UsageSource::CliText`.
   - Classifies CLI errors (`CredentialsMissing`, `Unauthorized`, `RateLimited`, `InvalidResponse`) identically to `ai-usage-gauge/kiro.rs`.

### 3.6 Backward Compatibility & CLI Surface
- `utilities::usage::subscription_usage(vendor, protocol_version, executable, env, clock, cancel)` keeps its exact public signature:
  - Validates `protocol_version == "1.0"` BEFORE capability check or execution (`UnsupportedProtocolVersion`).
  - Validates `vendor.supports_usage()` (`UnsupportedCapability { code: -32040 }`).
  - Builds a default `UsageContext` from `(env, executable, clock)` (with `CliStdio` for Claude and `AppServerStdio` for Codex, preserving existing CLI/test contracts) and dispatches through `UsageRegistry::default_providers()`.
  - Maps `UsageFetchError` cleanly into `AgentError` (`Cancelled -> Cancelled`, `UnsupportedVendor -> UnsupportedCapability(-32040)`, protocol/parse errors -> `Protocol(-32010)`, CLI/process errors -> `Process(...)`).
- `crates/ai-agents/noko-ai-agents/src/cli/commands.rs` (`subscription-usage`): preserves existing JSON keys (`vendor`, `status`, `limitHit`, `nextResetAt`, `windows` with `kind`, `minutes`, `utilizationPct`, `resetsAt`, `limitHit`) and appends the normalized fields (`planTier`, `source`, `capturedAt`, `credits`, and per-window `windowSeconds`, `remainingPct`, `used`, `limit`).

---

## 4. Intentional Divergences from `ai-usage-gauge` Reference

1. **Zero `unsafe` & Zero `portable-pty` / Raw `libc`**: `ai-usage-gauge`'s `muse.rs`, `kiro.rs`, and `gemini.rs` use `unsafe { libc::fcntl / poll / kill }` and `portable_pty`. Noko forbids `unsafe_code` workspace-wide and uses offline-locked dependencies: all subprocess management in `utilities::usage` uses safe `tokio::process::Command` + `driver::proc::{spawn_piped_group, terminate_process_group}` (`rustix::process::kill_process_group`) behind `UsageCommandRunner`.
2. **Zero `std::env` in Library Crates (`noko-archtest`)**: `ai-usage-gauge` calls `std::env::var_os("PATH" | "HOME" | "CLAUDE_CONFIG_DIR" | "CODEX_HOME")`. Noko resolves all paths and binaries strictly from injected `UsageContext.env: EnvMap`.
3. **`noko-httpx` Instead of `reqwest`**: `ai-usage-gauge` uses `reqwest`. Noko reuses `StreamingHttpTransport` (`HttpxTransport` with `RedirectPolicy::RefuseRedirects`, `Destination::Public`, bounded `1 MiB` reads, and `noko-redact` secret scrubbing before truncation).
4. **Dual-Strategy Claude & Codex Fetchers**: Preserves Noko's existing zero-credential-read CLI stdio usage paths (`claude control_request: get_usage` and `codex app-server account/rateLimits/read`) as the default for `subscription_usage(...)` while exposing `ai-usage-gauge`'s OAuth/WHAM API + Codex JSONL fallback strategies through the same `SubscriptionUsageProvider` trait.
5. **Kiro Credit-to-Window Normalization**: In addition to `UsageCredits`, Kiro emits a `UsageWindowKind::BillingCycle` entry with `used`, `limit`, `utilization_pct`, and `resets_at` so callers reading `windows` (like `SubscriptionQuotaProbe`) work uniformly across all five vendors.

---

## 5. Security, Boundedness, and Verification Contract

### 5.1 Security & Archtest Invariants
- `#![forbid(unsafe_code)]` across all workspace crates; zero `std::env` calls in any library crate (`noko-archtest` `EnvIsolation`).
- Every touched `.rs` file strictly `< 1000` lines (`noko-archtest` `FileLengthLimit`).
- Strict argv validation on `muse acp` (`--provider` allowlist `echo|meta|local`, no NUL/control/leading-dash values, never passing `--disable-sandbox` or `--trust-workspace`) and fixed argv on usage probes (`muse usage --json`, `kiro-cli chat [--v2] --no-interactive /usage`).
- Subprocess output capped at 64 KiB per stream for usage probes (`1 MiB` ACP frame limit / `4 MiB` text limit for `muse-acp`); HTTP responses capped at `1 MiB` with `RedirectPolicy::RefuseRedirects` and `Destination::Public`.
- All authorization headers, tokens, and credential payloads wrapped in `SecretString` / redacted via `noko-redact` before any error formatting or truncation; never logged or printed in tests.

### 5.2 Deterministic Test Matrix (Zero Live Network / Zero Real User Credentials)
1. **`muse-acp` Unit & Integration Tests (`crates/ai-agents/noko-ai-agents/tests/acp_external/`)**:
   - Argv validation & startup model resolution (`--provider echo|meta|local`, `--no-session-log`, conflicting `--no-session-log` + resume/session_reuse, invalid provider, leading-dash/NUL/oversized rejection), plus explicit mock-launcher assertions for:
     - placeholder `"muse"` via `config.model = Some("muse")` AND via `config.arguments = ["--model", "muse"]` (neither emits a literal `--model muse` argv flag nor calls `session/set_model`),
     - host-granted concrete model (emits `["--model", <granted>]` and calls `session/set_model` when advertised),
     - ungranted concrete model via either channel (fails closed BEFORE spawn),
     - conflicting models (`concrete-a` vs `concrete-b` and `concrete-a` vs `"muse"` placeholder -> fails closed BEFORE spawn).
   - Full ACP v1 mock-launcher lifecycle: `initialize` -> `session/new` -> optional `session/set_model` -> `session/prompt` streaming `agent_message_chunk` -> `end_turn`; `session/load` resume happy path and `loadSession: false` fail-closed refusal; error response (`-32012`), invalid `stopReason`, frame/text limit overflow, permission deny/ask/readonly enforcement, and cancellation (`session/cancel` + process-group cleanup).
   - `MultiVendorExecutor` dispatch, `DefaultReadinessChecker` for `Vendor::MuseAcp`, and workflow/adapter/modelcatalog/composition routing tests for `muse-acp` / `muse-acp-agent`.
2. **Unified Subscription Usage Contract Tests (`crates/ai-agents/noko-ai-agents/tests/cli_and_usage/`)**:
   - `muse usage --json`: allowance with 5h + weekly windows (epoch ms, epoch sec, RFC3339, `tier`/`planType`), `server_sent_no_usage` (0% used / 100% remaining), `not_logged_in`/`api_key`/`no_allowance` -> `CredentialsMissing`, `unauthorized`/`token_expired` -> `Unauthorized`, non-zero exit + stderr error classification (`RateLimited`, `Unauthorized`, `CredentialsMissing`, `InvalidResponse`), invalid/negative/NaN utilization, timeout/cancellation, and mock command runner execution.
   - `gemini_usage` lifecycle tests: mock `agy` that atomically publishes valid Antigravity quota JSON to `status.json`, emits no `stdout` JSON, and remains alive (`sleep 60`) waiting for shutdown — verify BOTH `Vendor::Antigravity` and `Vendor::Gemini` return the normalized `SubscriptionUsage` snapshot well before the deadline and reap the child process on success, timeout, and cancellation; plus bounded-read (`> 1 MiB` rejected), disabled-window, `reset_in_seconds`, and `stdout`-fallback fixtures.
   - `kiro_usage` capacity & parsing tests:
     - implicit zero-capacity fixture (`Trial credits: 0/0` without explicit `%`) verifying `credits.{used, limit, balance} == Some(0.0)`, `credits.used_percent == None`, `BillingCycle` window `utilization_pct == 100.0` / `remaining_pct == 0.0` / `limit_hit == true`, `status == UsageStatus::LimitHit`, and mesh `headroom_from_windows` yields `remaining_ratio == 0.0` & `rate_limited == true`;
     - explicit zero-capacity fixture (`Credits (0 of 0 covered in plan), 0%`) verifying `credits.{used, limit, balance} == Some(0.0)`, `credits.used_percent == Some(0.0)`, `BillingCycle` window `utilization_pct == 100.0` / `remaining_pct == 0.0` / `limit_hit == true`, `status == UsageStatus::LimitHit`, and mesh `headroom_from_windows` yields `remaining_ratio == 0.0` & `rate_limited == true`;
     - positive-capacity fixture without explicit `%` (`Trial credits: 25/100`) verifying measured `25.0%` utilization / `75.0%` remaining; plus primary credits with explicit `%`, `Bonus credits`, ANSI stripping, `--v2` fallback, and error classification.
   - `usage_process_group` drop-cleanup tests: mock usage command that spawns a same-group background descendant (writing descendant PID to a file) and stalls, wrapped in an outer `tokio::time::timeout` shorter than `ctx.timeout` (mirroring `src/composition/mesh.rs`'s 10s timeout vs 15s runner timeout) — verify dropping the future terminates BOTH direct child and descendant without another poll, alongside normal exit, explicit cancellation, and `> 64 KiB` output overflow tests.
   - Unified `SubscriptionUsageProvider` contract test suite exercising ALL FIVE vendors (Claude CLI stdio + OAuth API, Codex app-server stdio + WHAM API + JSONL session fallback, Gemini/Antigravity, Kiro, Muse) through `UsageRegistry` verifying normalized fields (`vendor`, `plan_tier`, `status`, `limit_hit`, `next_reset_at`, `windows`, `credits`, `source`, `captured_at`).
   - Unsupported vendors (`OpenAi`, `Anthropic`, `OpenRouter`, `Cursor`, `CursorAcp`, `OpenCodeAcp`, `PiRpc`, `CursorApi`) fail closed with `-32040` / `UnsupportedVendor`.

### 5.3 Required Verification Commands
Run with `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR=$HOME/.noko-tmp NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1`:
- Scoped `mise exec -- cargo nextest run -p noko-ai-agents` (including `-E 'test(muse_acp)'`, `-E 'test(gemini_usage)'`, `-E 'test(kiro_usage)'`, `-E 'test(usage_process_group)'`, and usage contract tests) and scoped nextest for each touched crate (`noko-workflow`, `noko-modelcatalog`, `noko-adapter`, `noko-server`, `noko-app-core`, `noko-tui`, `noko-orchestrator`, root crate `noko` tests for touched composition modules).
- Scoped formal oracle rebuild, vector regeneration, manifest verification, and replay for `Agents.AgentDriverPolicy` (verifying `supportsUsage == true` for `museAcp`, `kiroAcp`, `antigravity`, `gemini`, `claudeCode`, `codex`):
  - `mise run formal:vectors -- --module Agents.AgentDriverPolicy`
  - `mise exec -- cargo run --locked --offline -p noko-formal-harness --bin noko-formal-vectors -- verify-manifest`
  - `NOKO_FORMAL_MODULES=Agents.AgentDriverPolicy mise exec -- cargo nextest run --locked --offline -p noko-formal-harness -E 'test(replay_available_vectors) or test(manifest_is_current)'`
- `mise exec -- cargo fmt --all -- --check`
- `mise exec -- cargo clippy -p noko-ai-agents ... --all-targets -- -D warnings`
- `mise exec -- cargo nextest run -p noko-archtest` verifying zero `EnvIsolation`, `FileLengthLimit`, `UnsafeCodeBoundary`, and `GatewayBan` violations.

---

## 6. References
- `design-docs/specs/design-aiagents-acp.md` — AI Agents & ACP v1/v2 baseline specification
- `design-docs/specs/command.md` — CLI options and `NOKO_*` environment variables
- `design-docs/specs/decisions.md` — Binding owner decisions (`D1`-`D39`)
- Read-only local reference: `/Users/taco/gits/tacogips/ai-usage-gauge/crates/ai-usage-core/src/rate_limits/{mod,claude,codex,gemini,kiro,muse}.rs`
- CLI reference: Muse Code 1.4.25 (`muse acp --help`, `muse usage --help`)
