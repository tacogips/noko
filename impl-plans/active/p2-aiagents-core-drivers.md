# AI Agents Core and Drivers Implementation Plan (Umbrella)

**Status**: Ready (Authorized under `IMPL-02`; delegated to focused child plans `p2-01`, `p2-02`, `p2-03`, `p2-04`, `p2-06`, `p2-07`, `p2-10`)
**Design Reference**: [AI Agents](../../design-docs/specs/design-aiagents-acp.md#5-subsystem-4-ai-agents-runtime-drivers-utilities-embedding-and-cli-noko-ai-agents), sections 1.1, 1.2, 5.1, 5.2, 6, 7.2, 8.1 item 3, and 8.2 item 8; [decisions](../../design-docs/specs/decisions.md) D1–D21
**Created**: 2026-11-28
**Last Updated**: 2026-11-29

## Design Document Reference

### Summary
Implement the session-oriented AI Agents core, routing, policy, bounded process/line-exchange runner, CLI drivers (Claude Code, Cursor CLI, Antigravity), HTTP transport/SSE/`WriteRetry` engine, and HTTP vendor drivers (OpenAI, Anthropic, Gemini, OpenRouter, Cursor API) in `crates/ai-agents/noko-ai-agents` (`package = "noko-ai-agents"`), wired into root `Cargo.toml` and offline `Cargo.lock` using only already-locked workspace crates (zero `reqwest`, `clap`, `async-trait`, or `sha2`).

### Scope and Owner Rulings
- **Owner Authorization (`IMPL-02`)**: Rust production implementation is explicitly authorized.
- **OpenCode Excluded (`IMPL02-DESIGN-OPENCODE-SCOPE` RESOLVED)**: OpenCode is explicitly OUT OF SCOPE; implement the exact 9 vendors modeled in `formal/NokoSpec/Agents/AgentDriverPolicy.lean` (`ClaudeCode`, `Codex`, `Cursor`, `Antigravity`, `CursorApi`, `OpenAi`, `Anthropic`, `Gemini`, `OpenRouter`).
- **Child Plan Delegation** (all declare `artifactRoots: ["target", ".mise/cache"]` and strictly disjoint `writePaths`):
  - Wave 1: `impl-plans/active/p2-01-workspace-core-contracts.md` (`Cargo.toml`, `Cargo.lock`, crate manifests, frozen module tree, `src/core/`, `src/env.rs`, `src/executor.rs`).
  - Wave 2 (parallel): `impl-plans/active/p2-02-routing-policy.md` (`src/routing/`, `src/policy/`), `impl-plans/active/p2-03-proc-lineexchange.md` (`src/driver/proc/`, `src/driver/lineexchange/`), `impl-plans/active/p2-04-httpturn-transport.md` (`src/driver/httpturn/`).
  - Wave 3 (parallel): `impl-plans/active/p2-06-cli-drivers.md` (`src/driver/{cliturn,claudecode,cursor,antigravity}/`), `impl-plans/active/p2-07-http-vendors.md` (`src/driver/{openai,anthropic,gemini,openrouter,cursorapi}/`).
  - Wave 4: `impl-plans/completed/p2-10-usage-dispatch-cli-bin.md` (`src/driver/dispatch/` 9-vendor dispatch root + CLI/binary).

## Modules and Locked Foundation Bindings

Eight module groups partition the core and driver surface under `crates/ai-agents/noko-ai-agents/src/`; every Rust file MUST stay strictly `< 1000` lines, inherit `[lints] workspace = true` (`unsafe_code = "forbid"`, `clippy::all = "deny"`), and contain zero `std::env::*` calls. All dyn-compatible async traits return `Pin<Box<dyn Future<Output = ...> + Send + '_>>` (zero `async-trait`).

### 1. Core & Env: `crates/ai-agents/noko-ai-agents/src/core/`, `src/env.rs` (`p2-01`)
**Status**: NOT_STARTED
```rust
pub const AGENT_PROTOCOL_VERSION: &str = "1.0";
pub type EnvMap = std::collections::BTreeMap<String, String>;
pub enum Vendor { ClaudeCode, Codex, Cursor, Antigravity, CursorApi, OpenAi, Anthropic, Gemini, OpenRouter }
pub struct SessionConfig { pub vendor: Vendor, pub env: EnvMap, pub cursor_api: Option<CursorApiOptions> }
pub struct TurnInput;
pub struct TurnResult { pub vendor_session_id: Option<String> }
pub struct RetryPolicy { pub max_attempts: u32, pub initial_delay_ms: u64, pub max_delay_ms: u64 }
pub struct SecretString; // backed by zeroize::Zeroizing<String>
pub struct ChildEnvironment;
```
- [ ] Define validated types, redacted `SecretString`/`ChildEnvironment`, protocol checks, conflict-checked `NOKO_*`/`RIELA_*` env resolution, reserved runtime env guard, and total capability predicates for all 9 vendors.

### 2. Routing: `crates/ai-agents/noko-ai-agents/src/routing/` (`p2-02`)
**Status**: NOT_STARTED
```rust
pub struct ProviderConfiguration { pub name: String, pub base_url: url::Url, pub api_key_env: Option<EnvVarName> }
pub fn validate_provider(name: &str, base_url: &str, api_key_env: Option<&str>) -> Result<ProviderConfiguration, ProviderError>;
pub fn codex_configuration_overrides(provider: &ProviderConfiguration) -> Vec<String>;
pub fn claude_code_environment(provider: &ProviderConfiguration, env: &EnvMap) -> Result<ChildEnvironment, ProviderError>;
```
- [ ] Validate routing, custom/OpenRouter aliases, and reserved variables (`NOKO_*`/`RIELA_*`/`VEMNA_*`), and implement MCP v1/v2 validation and vendor rendering.

### 3. Policy: `crates/ai-agents/noko-ai-agents/src/policy/` (`p2-02`)
**Status**: NOT_STARTED
```rust
pub enum ToolPolicyPreset { NoTools, WebSearch }
pub enum PolicyError { UnsupportedPreset { vendor: Vendor, preset: ToolPolicyPreset }, TemplateResolutionFailed(String), PolicyBlocked(String), InvalidInput(String) }
pub fn resolve_arguments(templates: &[String], trusted: &TemplateValues, merged: &TemplateValues) -> Result<Vec<String>, PolicyError>;
```
- [ ] Implement 9-vendor preset matrix, exact Codex (18 disabled features) and Claude preset argv, and pre-render fail-closed trusted binding validation.

### 4. Executor: `crates/ai-agents/noko-ai-agents/src/executor.rs` (`p2-01`)
**Status**: NOT_STARTED
```rust
pub type BoxFuture<'a, T> = std::pin::Pin<Box<dyn std::future::Future<Output = T> + Send + 'a>>;
pub trait Executor: Send + Sync { fn open_session<'a>(&'a self, config: SessionConfig, client: std::sync::Arc<dyn ClientHandle>) -> BoxFuture<'a, Result<Box<dyn Session>, AgentError>>; }
pub trait Session: Send { fn prompt<'a>(&'a mut self, cancel: tokio_util::sync::CancellationToken, input: TurnInput, sink: &'a dyn EventSink) -> BoxFuture<'a, Result<TurnResult, AgentError>>; fn interrupt(&mut self) -> BoxFuture<'_, Result<(), AgentError>>; fn vendor_session_id(&self) -> Option<&str>; fn close(&mut self) -> BoxFuture<'_, Result<(), AgentError>>; }
pub trait ReadinessChecker: Send + Sync { fn readiness<'a>(&'a self, params: ReadinessParams) -> BoxFuture<'a, Result<ReadinessStatus, AgentError>>; }
pub trait EventSink: Send + Sync { fn emit<'a>(&'a self, event: AgentEvent) -> BoxFuture<'a, Result<(), AgentError>>; }
pub struct ScriptedExecutor;
```
- [ ] Implement readiness, `Pin<Box<dyn Future>>` consumer/driver seams (`ProcessRunner`, `ProcessSpawner`, `HttpTransport`, `PrivateStorage`, `AclProbe`), and deterministic `ScriptedExecutor`.

### 5. Process and line exchange: `crates/ai-agents/noko-ai-agents/src/driver/{proc,lineexchange}/` (`p2-03`)
**Status**: NOT_STARTED
- [ ] Implement safe Unix process-group lifecycle (`tokio::process::Command::process_group(0)` + `rustix::process::{kill_process_group, test_kill_process_group}`), `128 + signal` exit status, independent `16 MiB`-bounded per-stream framers BEFORE line accumulation on both `stdout` and `stderr` (never pairing `noko_procrun::SystemProcessRunner` with `on_line`), `2 KiB` redacted stderr tail, immediate group termination on overflow (`ProcessError::OutputLimitExceeded { stream }`), and bounded `LineExchange`.

### 6. CLI drivers: `crates/ai-agents/noko-ai-agents/src/driver/{cliturn,claudecode,cursor,antigravity}/` (`p2-06`)
**Status**: NOT_STARTED
- [ ] Implement one-child-per-turn `CliTurn`, `ClaudeCodeDriver`, `CursorDriver` (including `resolve_cursor_effort` with strict `gpt-5.5-` match and replacement-before-append), and `AntigravityDriver` (`agy`, `-p=<prompt>`, `NOKO_ANTIGRAVITY_AGENT_EXECUTABLE` / `RIELA_ANTIGRAVITY_AGENT_EXECUTABLE`). Update `vendor_session_id` ONLY on clean completed turns.

### 7. HTTP transport: `crates/ai-agents/noko-ai-agents/src/driver/httpturn/` (`p2-04`)
**Status**: NOT_STARTED
- [ ] Implement `HttpxTransport` directly atop `noko-httpx` (`RedirectPolicy::RefuseRedirects` + full-class `3xx` `is_redirection()` rejection before body read, explicit pre-`WriteRetry` `cancel.is_cancelled()` check handling `HttpxClient::execute`'s `HttpxError::Transport` return on cancel, `read_body`/`read_body_prefix` raced against `cancel`), incremental SSE framing (`http_body_util::BodyExt::frame()`, `60s` per-chunk idle timeout via `noko-clock`, `16 MiB` line cap), redaction before `500`-char excerpt truncation (`64 KiB` read), and `NokoSpec.Common.WriteRetry.decide` with saturating backoff (`noko-retry`) and zero post-write or response-stage replay.

### 8. HTTP vendors: `crates/ai-agents/noko-ai-agents/src/driver/{openai,anthropic,gemini,openrouter,cursorapi}/` (`p2-07`)
**Status**: NOT_STARTED
- [ ] Implement all 5 HTTP vendor contracts atop `driver::httpturn`; redact Gemini `?key=<k>` before any error excerpt; enforce `cursor-api` single-attempt (`safe_method = false`), explicit `Some(false)` serialization, no session reuse, and `-32602` on images / `web_search`.

## Formal Traceability and Cross-Cutting Constraints

- Trace `AgentDriverPolicy` in `formal/NokoSpec/Agents/AgentDriverPolicy.lean`: `dispatch_total_and_injective`, `readiness_iff_version_and_resource`, `mcp_implies_cli`, `permissions_with_agent_rejected`, `missing_env_always_rejected`, `reserved_env_rejected_in_provider`, `permission_policy_only_selects_offered`, `preset_support_sound`, `template_missing_or_null_rejected`, `template_injection_blocked`, and `transcription_classification_precedence`.
- Trace HTTP retry gate to `formal/NokoSpec/Common/WriteRetry.lean`: `written_never_retries`, `unsafe_never_retries`, `unknown_never_retries`.
- Enforce `D12` (zero `"gateway"` in user-facing text), `D14` (`NOKO_*` canonical, legacy aliases only in `env.rs`), `D15`/`D19` (idiomatic Rust, offline locked deps), `D21` (upstream defect remediation), `unsafe_code = "forbid"`, zero `std::env` in library `src/`, and `< 1000` lines per `.rs` file.

## Completion Criteria

- [ ] Child plans `p2-01`, `p2-02`, `p2-03`, `p2-04`, `p2-06`, `p2-07`, and `p2-10` completed and verified under `--locked`.
- [ ] `CARGO_TERM_QUIET=true cargo fmt -- --check`, `CARGO_TERM_QUIET=true cargo clippy --workspace --all-targets -- -D warnings`, and `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run --workspace --locked` exit `0`.
- [ ] `noko-archtest` passes with zero violations.

## Progress Log

### Session: 2026-11-28
- **Tasks Completed**: Umbrella plan authored.

### Session: 2026-11-29
- **Tasks Completed**: Normalized umbrella to canonical `crates/ai-agents/noko-ai-agents` path, locked offline foundation bindings (`noko-httpx`, `Pin<Box<dyn Future>>`, `ring`, `zeroize`, `rustix`, `noko-clock`, `noko-retry`, `noko-redact`), owner-resolved 9-vendor scope (`IMPL02-DESIGN-OPENCODE-SCOPE`), and child plan delegation (`p2-01`, `p2-02`, `p2-03`, `p2-04`, `p2-06`, `p2-07`, `p2-10`).
