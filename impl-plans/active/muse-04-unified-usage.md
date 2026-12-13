# Unified Per-Vendor Subscription Usage Interface Plan

**Plan ID**: `muse-04-unified-usage`
**Status**: In Progress
**Design Reference**: `design-docs/specs/design-muse-acp-and-unified-usage.md` (§3.1–§3.6, §4, §5.1–§5.3)
**Created**: 2026-12-13
**Last Updated**: 2026-12-13

## Related Plans
- **Depends On**: `impl-plans/active/muse-03-aiagents-muse-acp.md`
- **Next (Wave 4)**: `impl-plans/active/muse-05-adapter-and-server.md`

## Intent and Context
Replace the two-vendor `crates/ai-agents/noko-ai-agents/src/utilities/usage/mod.rs` with a unified, dyn-compatible `SubscriptionUsageProvider` trait and normalized `SubscriptionUsage` (`RateLimitSnapshot` alias) model covering Claude, Codex, Gemini/Antigravity, Kiro, and Muse (`muse usage --json`), aligned with the read-only reference semantics in `/Users/taco/gits/tacogips/ai-usage-gauge/crates/ai-usage-core/src/rate_limits/{mod,claude,codex,gemini,kiro,muse}.rs` using safe, zero-`unsafe`, zero-`std::env`, bounded Rust with explicit dependency injection (`UsageContext`) and full backward compatibility for existing `subscription_usage(...)` callers.

### Explicit Non-Goals
- Do NOT modify `/Users/taco/gits/tacogips/ai-usage-gauge` (read-only reference only).
- Do NOT add persistent disk cache stores, background polling loops, GUI/TUI widgets, or new uncached dependencies (`reqwest`, `portable-pty`, `async-trait`).
- Do NOT invoke real external network APIs, macOS Keychain, or real user credentials in any unit or integration test.
- Do NOT touch `.gitleaks.toml`, `testdata/audit/signoff.toml`, `Cargo.toml`, or `Cargo.lock`.

## Modules and Pinned Contracts

### 1. Core Unified Model, Trait, Context, and Registry (`utilities/usage/mod.rs`)

#### `crates/ai-agents/noko-ai-agents/src/utilities/usage/mod.rs`
**Status**: IMPLEMENTED
Imitate dyn-compatible `BoxFuture` traits in `crates/ai-agents/noko-ai-agents/src/executor.rs:21-51` and `StreamingHttpTransport` in `src/driver/httpturn/transport.rs:104-144`.
```rust
pub type RateLimitSnapshot = SubscriptionUsage;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum UsageStatus { Available, LimitHit, Stale, Unauthorized, Unavailable }

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum UsageSource { CliJson, CliStdio, CliText, OAuthApi, SessionFallback, Fixture }

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CreditUnit { Usd, Credits }

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum UsageErrorCode {
    CliMissing, CredentialsMissing, CredentialsUnreadable, TokenExpired,
    Unauthorized, RateLimited, HttpError, NetworkError, Timeout,
    InvalidResponse, UnsupportedVendor, Cancelled,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UsageWindowKind { FiveHour, Weekly, BillingCycle, Other(u64) }

#[derive(Debug, Clone, PartialEq)]
pub struct UsageWindow {
    pub kind: UsageWindowKind,
    pub minutes: u64,
    pub window_seconds: u64,
    pub utilization_pct: f64,
    pub remaining_pct: f64,
    pub used: Option<f64>,
    pub limit: Option<f64>,
    pub resets_at: Option<String>,
    pub limit_hit: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct UsageCredits {
    pub unit: CreditUnit,
    pub enabled: bool,
    pub unlimited: bool,
    pub used: Option<f64>,
    pub limit: Option<f64>,
    pub balance: Option<f64>,
    pub used_percent: Option<f64>,
    pub resets_at: Option<String>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct SubscriptionUsage {
    pub vendor: Vendor,
    pub plan_tier: Option<String>,
    pub status: UsageStatus,
    pub limit_hit: bool,
    pub next_reset_at: Option<String>,
    pub windows: Vec<UsageWindow>,
    pub credits: Option<UsageCredits>,
    pub source: UsageSource,
    pub captured_at: chrono::DateTime<chrono::Utc>,
    pub error_code: Option<UsageErrorCode>,
}

pub trait SubscriptionUsageProvider: Send + Sync {
    fn vendor(&self) -> Vendor;
    fn fetch<'a>(&'a self, ctx: &'a UsageContext, cancel: CancellationToken)
        -> BoxFuture<'a, Result<SubscriptionUsage, UsageFetchError>>;
}
```
- Provide `UsageStatus::as_str(&self) -> &'static str` and `Display`.
- Provide `UsageCommandSpec { executable, args, cwd, env, timeout, max_output_bytes, watch_status_file: Option<PathBuf> }`, `UsageCommandOutput { success, exit_code, stdout, stderr, status_file: Option<Vec<u8>> }`, `UsageCommandRunner` trait, `UsageFileReader` trait, `ClaudeUsageStrategy::{CliStdio, OAuthApi}`, `CodexUsageStrategy::{AppServerStdio, WhamApiWithFallback}`, `UsageContext` (including `allow_macos_keychain: bool` defaulting to `false`, `timeout` default 15s clamped `1..=120s`), and `UsageRegistry::default_providers()`.
- Preserve exact backward-compatible `pub async fn subscription_usage(vendor, protocol_version, executable, env, clock, cancel) -> Result<SubscriptionUsage, AgentError>` signature:
  - Validate `protocol_version == "1.0"` BEFORE capability check or spawn (`UnsupportedProtocolVersion`).
  - Validate `vendor.supports_usage()` (`UnsupportedCapability { code: -32040 }`).
  - Build default `UsageContext` (`CliStdio` for Claude, `AppServerStdio` for Codex, `allow_macos_keychain: false`), dispatch via `UsageRegistry::default_providers()`, and map `UsageFetchError` into `AgentError`.

### 2. Zero-Unsafe Bounded Runner and File Reader (`utilities/usage/runner.rs`)

#### `crates/ai-agents/noko-ai-agents/src/utilities/usage/runner.rs` (NEW)
**Status**: IMPLEMENTED
Imitate `driver/proc/spawn.rs` (`ProcessGroupGuard`, `spawn_piped_group`, `terminate_process_group`).
- `DefaultUsageCommandRunner`:
  - Uses `0700` temp working dir when `spec.cwd.is_none()`.
  - Clears ambient env, passes explicit `spec.env` + `NO_COLOR=1`.
  - Immediately wraps `(child, pgid)` in armed `ProcessGroupGuard` so dropping the future (e.g. `src/composition/mesh.rs`'s 10s outer `tokio::time::timeout`) kills the entire process group via `rustix::process::kill_process_group(SIGKILL)` without another async poll.
  - Drains `stdout` and `stderr` concurrently with a hard per-stream `spec.max_output_bytes` (default 64 KiB) cap; overflow immediately stops the process group and returns `UsageErrorCode::InvalidResponse`.
  - **Live `watch_status_file` support (DESIGN-GEMINI-PROBE-LIFECYCLE)**: When `spec.watch_status_file` is `Some(path)`, races under ONE shared deadline (`spec.timeout`) and `cancel.cancelled()`: polls `path` every 50ms via `clock.sleep` with bounded read (`<= 1 MiB`) and validity probe (`serde_json::from_slice` + `gemini::is_valid_antigravity_status`); as soon as valid status bytes appear while the child is alive, writes EOT (`0x04`) / closes stdin, waits up to `min(250ms, remaining)` for clean exit, terminates & reaps the process group, and returns `status_file: Some(bytes)`. If child exits first, checks `path` one final time before returning `stdout`/`stderr`.
- `DefaultUsageFileReader`:
  - Bounded `read_bounded(path, max_bytes)` (using `Read::take(max_bytes + 1)` so `> max_bytes` fails closed), `list_jsonl_by_mtime_desc(dir, max_files)`, and `read_claude_credentials(claude_dir, env, allow_macos_keychain, commands, cancel)` (never invokes `/usr/bin/security` unless `allow_macos_keychain == true` on `#[cfg(target_os = "macos")]`).

### 3. Five Per-Vendor Providers

#### `crates/ai-agents/noko-ai-agents/src/utilities/usage/muse.rs` (NEW)
**Status**: IMPLEMENTED
Reference `/Users/taco/gits/tacogips/ai-usage-gauge/crates/ai-usage-core/src/rate_limits/muse.rs` (read-only).
- `MuseUsageProvider` (`Vendor::MuseAcp`): invokes `<muse> usage --json` via `ctx.commands` (`resolve_vendor_executable`).
- Pure `parse_muse_usage_json(raw: &str, now: DateTime<Utc>) -> Result<SubscriptionUsage, UsageFetchError>` and `classify_muse_error(output: &str) -> UsageErrorCode`.
- Handle `allowance` (`tier | planType | plan_type`, `observedAtMs | observed_at_ms | observedAt | observed_at`, `window | fiveHour | five_hour`, `weekly`, epoch ms `>= 1e12` vs sec `< 1e12` vs RFC3339), absent `allowance` with `reason == "server_sent_no_usage"` -> `Available` snapshot with 5h + weekly at `0.0%` used / `100.0%` remaining / `resets_at: None`, `"not_logged_in" | "api_key" | "no_allowance"` -> `CredentialsMissing`, `"unauthorized" | "token_expired"` -> `Unauthorized`, else error classification (`source: UsageSource::CliJson`).

#### `crates/ai-agents/noko-ai-agents/src/utilities/usage/claude.rs` (NEW)
**Status**: IMPLEMENTED
Reference existing `utilities/usage/mod.rs:79-135` AND `/Users/taco/gits/tacogips/ai-usage-gauge/crates/ai-usage-core/src/rate_limits/claude.rs` (read-only).
- `ClaudeUsageProvider` (`Vendor::ClaudeCode`):
  - `CliStdio`: `LineExchange` (now drop-guarded) `control_request: get_usage` -> `source: UsageSource::CliStdio`.
  - `OAuthApi`: reads `<CLAUDE_CONFIG_DIR|HOME/.claude>/.credentials.json` via `ctx.files`, checks `expires_at <= now_ms` (`TokenExpired`), calls `GET https://api.anthropic.com/api/oauth/usage` via `ctx.http.send_buffered_to(..., Destination::Public, 1_048_576, &cancel)` with redacted `SecretString` bearer header and `anthropic-beta: oauth-2025-04-20`, parses `five_hour`, `seven_day`, `extra_usage` (`CreditUnit::Usd`, cents `/ 100.0`) -> `source: UsageSource::OAuthApi`.

#### `crates/ai-agents/noko-ai-agents/src/utilities/usage/codex.rs` (NEW)
**Status**: IMPLEMENTED
Reference existing `driver/codex/appserver.rs:81` AND `/Users/taco/gits/tacogips/ai-usage-gauge/crates/ai-usage-core/src/rate_limits/codex.rs` (read-only).
- `CodexUsageProvider` (`Vendor::Codex`):
  - `AppServerStdio`: `appserver::read_rate_limits` (now drop-guarded) -> `source: UsageSource::CliStdio`.
  - `WhamApiWithFallback`: reads `<CODEX_HOME|HOME/.codex>/auth.json` via `ctx.files`, calls `GET https://chatgpt.com/backend-api/wham/usage` via `ctx.http.send_buffered_to(..., Destination::Public, 1_048_576, &cancel)`, parses `rate_limit.{primary_window, secondary_window}`, `plan_type`, `credits`; on non-cancelled API failure falls back to bounded reverse-line scan of up to 10 newest `<CODEX_HOME>/sessions/**/*.jsonl` (`event_msg`/`token_count`/`rate_limits`, discarding expired windows `resets_at <= now`) returning `status: UsageStatus::Stale`, `source: UsageSource::SessionFallback`.

#### `crates/ai-agents/noko-ai-agents/src/utilities/usage/gemini.rs` (NEW)
**Status**: IMPLEMENTED
Reference `/Users/taco/gits/tacogips/ai-usage-gauge/crates/ai-usage-core/src/rate_limits/gemini.rs` (read-only).
- `GeminiUsageProvider::new(vendor: Vendor)` registered for BOTH `Vendor::Antigravity` and `Vendor::Gemini` (resolving executable via `ctx.executable_override` -> `NOKO_ANTIGRAVITY_AGENT_EXECUTABLE` / `RIELA_ANTIGRAVITY_AGENT_EXECUTABLE` -> `"agy"`).
- Uses `ctx.commands` with `watch_status_file` (`status.json`), `--settings '{"statusLine":{"type":"command","command":"umask 077; /bin/cat > status.tmp && /bin/mv -f status.tmp status.json"}}'`, `TERM=xterm-256color`, `NO_COLOR=1`.
- Consumes `output.status_file` if present, else falls back to parsing non-empty `output.stdout`.
- Pure `parse_gemini_status_json(vendor: Vendor, value: &Value, now: DateTime<Utc>) -> Result<SubscriptionUsage, UsageFetchError>` validating `product == "antigravity"`, `plan_tier`, `quota["gemini-5h"]` (18,000s), `quota["gemini-weekly"]` (604,800s), skipping `disabled: true`, validating `remaining_fraction in 0.0..=1.0`, `utilization_pct = (1.0 - remaining_fraction) * 100.0`, `reset_time` or `reset_in_seconds`.

#### `crates/ai-agents/noko-ai-agents/src/utilities/usage/kiro.rs` (NEW)
**Status**: IMPLEMENTED
Reference `/Users/taco/gits/tacogips/ai-usage-gauge/crates/ai-usage-core/src/rate_limits/kiro.rs` (read-only).
- `KiroUsageProvider` (`Vendor::KiroAcp`): invokes `<kiro-cli> chat --v2 --no-interactive /usage`, retrying once without `--v2` when non-zero output references `--v2` + unknown/unrecognized option.
- Pure `strip_ansi(&str) -> String`, `parse_kiro_usage_text(&str, DateTime<Utc>) -> Result<SubscriptionUsage, UsageFetchError>`, `classify_kiro_error(&str) -> UsageErrorCode`.
- **Zero-Capacity-First Normalization (DESIGN-KIRO-ZERO-CAPACITY)**:
  1. Preserve exact observed `credits: Some(UsageCredits { unit: Credits, enabled: true, unlimited: false, used: Some(used), limit: Some(limit), balance: Some((limit - used).max(0.0)), used_percent: percent.or_else(|| (limit > 0.0).then_some(used / limit * 100.0)), resets_at })`.
  2. Check `limit == 0.0` FIRST (before branching on `percent`):
     - If `limit == 0.0` (both `Credits (0 of 0 covered in plan), 0%` AND `Trial credits: 0/0`): validate any explicit `percent` is finite and `>= 0.0`, emit `BillingCycle` window with `utilization_pct = 100.0`, `remaining_pct = 0.0`, `used = Some(used)`, `limit = Some(0.0)`, `limit_hit = true`, and top-level `status = UsageStatus::LimitHit`, `limit_hit = true`.
     - Else if `percent == Some(pct)`: validate finite `>= 0.0`, `utilization_pct = pct`, `remaining_pct = (100.0 - pct).clamp(0.0, 100.0)`, `limit_hit = pct >= 100.0`.
     - Else (`limit > 0.0 && percent.is_none()`): `pct = (used / limit) * 100.0`, `utilization_pct = pct`, `remaining_pct = (100.0 - pct).clamp(0.0, 100.0)`, `limit_hit = pct >= 100.0`.

### 4. CLI JSON Formatting and Deterministic Test Suites

#### `crates/ai-agents/noko-ai-agents/src/cli/commands.rs`
**Status**: IMPLEMENTED
- Update `"subscription-usage"` JSON mapping (line 134): keep all existing keys (`vendor`, `status` via `u.status.as_str()`, `limitHit`, `nextResetAt`, `windows` with `kind` adding `"billingCycle"`, `minutes`, `utilizationPct`, `resetsAt`, `limitHit`) and append `planTier`, `source`, `capturedAt`, `credits`, and per-window `windowSeconds`, `remainingPct`, `used`, `limit`.

#### `crates/ai-agents/noko-ai-agents/tests/cli_and_usage/{main,usage,muse_usage,gemini_usage,kiro_usage,usage_contract,usage_process_group}.rs`
**Status**: IMPLEMENTED
- Register the 5 new modules in `tests/cli_and_usage/main.rs`, preserve all existing tests in `usage.rs`, and implement full deterministic mock-command / mock-HTTP / mock-file coverage.

## Key Pitfalls and What Not To Do
- **Zero `std::env` in library code**: Every env/path lookup MUST use `ctx.env: EnvMap`; `noko-archtest` fails on any `std::env::var*` call in `crates/**/src`.
- **Zero `unsafe` code**: Never use `libc::poll`/`fcntl`/`kill` or PTY FFI; use `tokio::io::AsyncReadExt` + `ProcessGroupGuard` (`rustix::process::kill_process_group`).
- **Kiro zero-capacity ordering**: ALWAYS check `limit == 0.0` BEFORE `percent.is_some()` so `Credits (0 of 0 covered in plan), 0%` yields `remaining_pct == 0.0` and `status == LimitHit` while keeping `credits.used_percent == Some(0.0)`.
- **Secret redaction**: Never include bearer tokens or raw credential JSON in `UsageFetchError` messages; scrub HTTP error excerpts through `noko_redact::Redactor` before truncation.
- **Line limits**: Every new/touched `.rs` file must remain strictly `< 1000` lines.

## Test Matrix
- `muse_usage`:
  - `allowance` with 5h + weekly windows (epoch ms, epoch sec, RFC3339, `tier`/`planType`) -> normalized `SubscriptionUsage` with `source == CliJson`.
  - `{"reason": "server_sent_no_usage"}` -> `Available`, 5h + weekly at `0.0%` used / `100.0%` remaining / `resets_at: None`.
  - `not_logged_in` / `api_key` / `no_allowance` -> `CredentialsMissing`; `unauthorized` / `token_expired` -> `Unauthorized`.
  - Non-zero exit stderr classification (`429`/`rate limit` -> `RateLimited`, `401` -> `Unauthorized`, `muse login` -> `CredentialsMissing`, garbage -> `InvalidResponse`); negative/NaN/empty windows -> `InvalidResponse`.
- `gemini_usage`:
  - Fake `agy` atomically publishing valid Antigravity quota JSON to `status.json`, emitting zero `stdout`, and blocking (`sleep 60`) -> BOTH `Vendor::Antigravity` and `Vendor::Gemini` return normalized snapshot before deadline AND child is terminated/reaped.
  - Same child under timeout and cancellation -> returns `Timeout` / `Cancelled` AND child is reaped.
  - `status.json > 1 MiB` -> rejected; disabled window skipped; `reset_in_seconds` computed from injected `FakeClock`; `stdout`-fallback fixture succeeds.
- `kiro_usage`:
  - `Trial credits: 0/0` (no `%`) -> `credits.used_percent == None`, `credits.{used,limit,balance} == Some(0.0)`, `BillingCycle` `utilization_pct == 100.0`, `remaining_pct == 0.0`, `limit_hit == true`, `status == LimitHit`.
  - `Credits (0 of 0 covered in plan), 0%` -> `credits.used_percent == Some(0.0)`, `BillingCycle` `utilization_pct == 100.0`, `remaining_pct == 0.0`, `limit_hit == true`, `status == LimitHit`.
  - `Trial credits: 25/100` -> `credits.used_percent == Some(25.0)`, `utilization_pct == 25.0`, `remaining_pct == 75.0`, `status == Available`.
  - Primary credits with `%`, `Bonus credits`, ANSI escape stripping, `--v2` unrecognized fallback retry, error classification.
- `usage_process_group`:
  - Mock usage command spawning a same-group background descendant (writing PID to file) and stalling, wrapped in an outer `tokio::time::timeout` shorter than `ctx.timeout` -> dropping future kills BOTH direct child and descendant without another poll; normal exit, explicit cancel, and `> 64 KiB` output overflow verified.
- `usage_contract`:
  - Unified `UsageRegistry` / `SubscriptionUsageProvider` contract test across ALL FIVE vendors (Claude `CliStdio` + `OAuthApi` including expired token & `extra_usage` USD credits, Codex `AppServerStdio` + `WhamApiWithFallback` including JSONL reverse-scan fallback with stale/expired window pruning, Gemini/Antigravity, Kiro, Muse) verifying all normalized fields and `-32040` / `UnsupportedVendor` for unsupported vendors.

## Module Status

| Module | File Path | Status | Tests |
|---|---|---|---|
| Core usage types & trait | `crates/ai-agents/noko-ai-agents/src/utilities/usage/mod.rs` | IMPLEMENTED | `usage`, `usage_contract` |
| Safe runner & file reader | `crates/ai-agents/noko-ai-agents/src/utilities/usage/runner.rs` | IMPLEMENTED | `usage_process_group`, `gemini_usage` |
| Muse provider | `crates/ai-agents/noko-ai-agents/src/utilities/usage/muse.rs` | IMPLEMENTED | `muse_usage` |
| Claude provider | `crates/ai-agents/noko-ai-agents/src/utilities/usage/claude.rs` | IMPLEMENTED | `usage`, `usage_contract` |
| Codex provider | `crates/ai-agents/noko-ai-agents/src/utilities/usage/codex.rs` | IMPLEMENTED | `usage`, `usage_contract` |
| Gemini provider | `crates/ai-agents/noko-ai-agents/src/utilities/usage/gemini.rs` | IMPLEMENTED | `gemini_usage` |
| Kiro provider | `crates/ai-agents/noko-ai-agents/src/utilities/usage/kiro.rs` | IMPLEMENTED | `kiro_usage` |
| CLI JSON & integration tests | `src/cli/commands.rs`, `tests/cli_and_usage/*.rs` | IMPLEMENTED | `cli_and_usage` |

## Verification Commands
```bash
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-04-unified-usage" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-04-unified-usage/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-ai-agents --lib --test cli_and_usage
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-04-unified-usage" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-04-unified-usage/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-archtest
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-04-unified-usage" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-04-unified-usage/build" mise exec -- cargo clippy -p noko-ai-agents --all-targets -- -D warnings
CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko-ai-agents -- --check
```
Expected evidence: all four commands exit `0`, every `muse_usage`, `gemini_usage`, `kiro_usage`, `usage_contract`, `usage_process_group`, `usage`, and `noko-archtest` test passes with zero `EnvIsolation` / `FileLengthLimit` / `UnsafeCodeBoundary` violations.

## Completion Criteria
- [x] `SubscriptionUsageProvider`, `SubscriptionUsage` (`RateLimitSnapshot`), `UsageContext`, and `UsageRegistry` implemented with zero `std::env` and zero `unsafe`
- [x] All five vendor providers (Claude, Codex, Gemini/Antigravity, Kiro, Muse) implemented and aligned with read-only `ai-usage-gauge` semantics and design divergences
- [x] Backward-compatible `subscription_usage(...)` and `cli/commands.rs` JSON output preserve existing callers
- [x] Live `agy` `status.json` polling, drop-safe process-group cleanup, and Kiro zero-capacity-first normalization verified by deterministic tests
- [x] Every touched `.rs` file `< 1000` lines and all verification commands exit `0`

## Progress Log
- 2026-12-13: Added the normalized model, context, registry scaffolding, provider modules, command runner, CLI mapping, and initial deterministic tests. An intermediate `noko-ai-agents` nextest aggregate passed 70 tests (log: `tmp/muse-acp-and-unified-usage/muse-04-unified-usage/nextest-attempt-01.log`). Implementation remains incomplete: runner lifecycle and edge-case coverage, injected-clock polling, provider mock matrices, compatibility integration, and the remaining required gates still need work. The aggregate predates subsequent changes and is not final verification.

- 2026-12-13: Implemented the remaining providers, injected credential reader, bounded traversal and Codex session tail reads, status polling and process cleanup tests. Current-source gates passed: ai-agents nextest 79/79 (`nextest-final-05.log`), architecture nextest 45/45 (`archtest-final-05.log`), clippy (`clippy-final-06.log`), and fmt (`fmt-final-04.log`); logs are under `tmp/muse-acp-and-unified-usage/muse-04-unified-usage/`. Independent integrity and implementation review remain pending.

- 2026-12-13: Redispatch repaired usage runner reaping, guard disarming and polling, provider normalization and error mapping, and deterministic regressions. Fresh gates: ai-agents nextest 82/82 (`redispatch-nextest.log`), architecture nextest 45/45 (`redispatch-archtest.log`), clippy (`redispatch-clippy.log`), and fmt (`redispatch-fmt.log`); logs are under `tmp/muse-acp-and-unified-usage/muse-04-unified-usage/`. Independent test-integrity and adversarial reviews remain pending.
