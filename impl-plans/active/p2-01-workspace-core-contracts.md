# IMPL-02 Wave 1: Workspace Wiring, Core Contracts, Env, and Executor Seams

**Plan ID**: `p2-01-workspace-core-contracts`
**Status**: In Progress
**Parent Umbrellas**: `impl-plans/active/p2-aiagents-core-drivers.md`, `impl-plans/active/p2-aiagents-codex-antigravity.md`, `impl-plans/active/p2-aiagents-agent-cli-embed.md`
**Depends On**: None
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§§1.1, 1.2, 5.1, 6, 7.2, 8.1 item 3, 8.2 item 8); `design-docs/specs/architecture.md` (§§1.2, 2, 3.3, 7.1, 7.2); `design-docs/specs/decisions.md` (`D1`–`D21`); `formal/NokoSpec/Agents/AgentDriverPolicy.lean`

---

## 1. Intent, Context, and Ownership

Wire `crates/ai-agents/noko-ai-agents` (package `noko-ai-agents`) and `bins/noko-ai-agents` (package `noko-ai-agents-cli`, binary `noko-ai-agents`) into the root Cargo workspace and offline `Cargo.lock`, pre-freeze all crate manifests and module-tree declarations (`src/lib.rs`, `src/driver/mod.rs`, `src/utilities/mod.rs`, and compiling submodule stubs), and implement the shared core types (`src/core/`), conflict-checked environment resolution (`src/env.rs`), and `Pin<Box<dyn Future>>` consumer/driver traits plus readiness and scripted test doubles (`src/executor.rs`). Freezing manifests, lockfile, module tree, and shared contracts in Wave 1 guarantees that all Wave 2–4 child plans execute with 100% disjoint `writePaths` and zero `Cargo.toml`/`Cargo.lock`/`lib.rs` contention under `--locked`.

Owner authorization for `IMPL-02` is binding. Per resolved owner ruling `IMPL02-DESIGN-OPENCODE-SCOPE`, OpenCode is explicitly OUT OF SCOPE; implement the exact closed 9-vendor catalog from `formal/NokoSpec/Agents/AgentDriverPolicy.lean`.

### Write Ownership

- **writePaths**: `Cargo.toml`, `Cargo.lock`, `crates/ai-agents/noko-ai-agents/Cargo.toml`, `crates/ai-agents/noko-ai-agents/src`, `crates/ai-agents/noko-ai-agents/tests/core_contracts.rs`, `bins/noko-ai-agents/Cargo.toml`, `bins/noko-ai-agents/src/main.rs`, `impl-plans/active/p2-01-workspace-core-contracts.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT implement routing, policy, process execution, HTTP transport, vendor drivers, ACP agent, utilities, in-process host, or CLI logic in this plan; create only compiling `mod.rs` stubs for those directories so Wave 2–4 plans own them cleanly.
- Do NOT alter `[profile.dev]`, `[profile.dev.package."*"]`, `[profile.release]`, `[workspace.package]`, `[workspace.lints]`, or the root `[package]` (`noko`) in root `Cargo.toml`.
- Do NOT introduce uncached crates (`reqwest`, `clap`, `async-trait`, `sha2`, `secrecy`) or access the network when updating `Cargo.lock`.
- Do NOT edit `AGENTS.md`, `CLAUDE.md`, `mise.toml`, `formal/NokoSpec/`, `crates/foundation/*`, `crates/sdk/*`, `crates/tooling/*`, or read-only repos (`/Users/taco/gits/tacogips/vemna`, `/Users/taco/gits/tacogips/riela`).
- Do NOT call `std::env::{var, var_os, vars, vars_os, set_var}` anywhere under `crates/ai-agents/noko-ai-agents/src/` (not even in `#[cfg(test)]` blocks inside `src/`, because `noko-archtest` scans all files under `crates/**/src`).
- Do NOT use `"gateway"` in package descriptions, help text, error prose, or user-facing strings (`D12`); keep every `.rs` file strictly `< 1000` lines.

---

## 2. Repository Patterns to Follow

- Workspace manifest, profiles, and lint inheritance: `Cargo.toml:1-113`, `crates/sdk/noko-google-auth/Cargo.toml:1-38`.
- Zero-unsafe redacted `SecretString` backed by `zeroize::Zeroizing<String>`: `crates/sdk/noko-oauth/src/secret.rs:1-34`.
- Dyn-compatible `Pin<Box<dyn Future<Output = ...> + Send + '_>>` traits: `crates/foundation/noko-clock/src/lib.rs:13-17`, `crates/sdk/noko-google-auth/src/http_auth.rs:12-25`.
- Unix `AclProbe` and `FsafeAclProbe` seam: `crates/sdk/noko-google-auth/src/storage/mod.rs:42-77`.
- `EnvMap` type alias: `crates/sdk/noko-tool-kit/src/runner.rs` (`BTreeMap<String, String>`).
- `noko-archtest` enforcement: `crates/tooling/noko-archtest/src/rules.rs:24-156`, `crates/tooling/noko-archtest/src/scan.rs:381-439`.

---

## 3. Deliverables and Pinned Contracts

### 3.1 Root `Cargo.toml`, Offline `Cargo.lock`, and Crate Manifests

1. Root `Cargo.toml`:
   - `[workspace] members`: `["crates/foundation/*", "crates/sdk/*", "crates/ai-agents/*", "crates/tooling/*", "bins/*"]`.
   - `[workspace] default-members`: retain all existing entries verbatim and append `"crates/ai-agents/noko-ai-agents"` and `"bins/noko-ai-agents"`.
   - Preserve `[profile.dev]`, `[profile.dev.package."*"]`, `[profile.release]`, `[workspace.package]`, `[workspace.lints]`, `[workspace.dependencies]`, and `[package]` verbatim.
2. `crates/ai-agents/noko-ai-agents/Cargo.toml`:
   - `[package] name = "noko-ai-agents"`, inheriting `version`, `edition`, `rust-version`, `license`, `repository` from workspace; `[lints] workspace = true` (`unsafe_code = "forbid"`, `clippy::all = "deny"`).
   - `[dependencies]`: path deps `noko-acp` (`../../sdk/noko-acp`), `noko-buildinfo`, `noko-cliargs`, `noko-clock`, `noko-flock`, `noko-fsafe`, `noko-httpx`, `noko-procrun`, `noko-redact`, `noko-retry` (all under `../../foundation/<name>`); workspace deps `base64`, `bytes`, `chrono`, `http`, `http-body-util`, `hyper` (`features = ["client", "http1", "http2"]`), `ring`, `serde` (`features = ["derive"]`), `serde_json`, `thiserror`, `tokio` (`features = ["io-std", "io-util", "macros", "net", "process", "rt", "signal", "sync", "time"]`), `tokio-util`, `url`, `uuid` (`features = ["v4"]`), `zeroize`.
   - `[target.'cfg(unix)'.dependencies]`: `rustix = { workspace = true, features = ["fs", "process"] }`.
   - `[dev-dependencies]`: `proptest`, `tempfile`, `tokio` (`features = ["macros", "rt-multi-thread"]`), `wiremock`.
3. `bins/noko-ai-agents/Cargo.toml` + stub `bins/noko-ai-agents/src/main.rs`:
   - `[package] name = "noko-ai-agents-cli"`, workspace metadata + `[lints] workspace = true`.
   - `[[bin]] name = "noko-ai-agents"`, `path = "src/main.rs"`.
   - `[dependencies]`: `noko-ai-agents = { path = "../../crates/ai-agents/noko-ai-agents" }`, `tokio` (`features = ["macros", "rt-multi-thread", "signal", "time"]`), `tokio-util`.
   - `[dev-dependencies]`: `serde_json`, `tempfile`.
   - Stub `bins/noko-ai-agents/src/main.rs`: minimal `fn main() {}` compiling cleanly until Wave 4 (`p2-10-usage-dispatch-cli-bin`).
4. Update `Cargo.lock` strictly offline via `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo check --workspace --all-targets`.

### 3.2 Frozen Module Tree (`crates/ai-agents/noko-ai-agents/src/`)

- `src/lib.rs` declares ONLY:
  `pub mod agent; pub mod cli; pub mod core; pub mod driver; pub mod env; pub mod executor; pub mod inproc; pub mod policy; pub mod routing; pub mod utilities;`
- `src/driver/mod.rs` declares ONLY:
  `pub mod anthropic; pub mod antigravity; pub mod claudecode; pub mod cliturn; pub mod codex; pub mod cursor; pub mod cursorapi; pub mod dispatch; pub mod gemini; pub mod httpturn; pub mod lineexchange; pub mod openai; pub mod openrouter; pub mod proc;`
- `src/utilities/mod.rs` declares ONLY:
  `pub mod decisions; pub mod models; pub mod transcription; pub mod usage;`
- Create minimal compiling `mod.rs` stubs for each downstream directory (`src/routing/mod.rs`, `src/policy/mod.rs`, all 14 `src/driver/*/mod.rs`, `src/agent/mod.rs`, `src/inproc/mod.rs`, `src/cli/mod.rs`, all 4 `src/utilities/*/mod.rs`).

### 3.3 Core Types (`crates/ai-agents/noko-ai-agents/src/core/`)

Split cleanly across submodules (`mod.rs`, `vendor.rs`, `types.rs`, `error.rs`, `secret.rs`), each `< 1000` lines:
- `pub const AGENT_PROTOCOL_VERSION: &str = "1.0";`
- `pub type EnvMap = std::collections::BTreeMap<String, String>;`
- `pub struct SecretString` backed by `zeroize::Zeroizing<String>` (`Debug`/`Display` emit `"[REDACTED]"`, `expose_secret(&self) -> &str`).
- `pub struct ChildEnvironment` wrapping `BTreeMap<String, SecretString>` (`Debug`/`Display`/`Serialize` redact all values to `"[REDACTED]"`; expose values only via explicit `iter_exposed()` at spawn/header construction).
- `pub enum Vendor` (exact 9 variants in order, matching `AgentDriverPolicy.lean`): `ClaudeCode`, `Codex`, `Cursor`, `Antigravity`, `CursorApi`, `OpenAi`, `Anthropic`, `Gemini`, `OpenRouter`.
  - Methods: `as_str(&self) -> &'static str` (`"claude-code"`, `"codex"`, `"cursor"`, `"antigravity"`, `"cursor-api"`, `"openai"`, `"anthropic"`, `"gemini"`, `"openrouter"`), `from_str`, `ALL: [Vendor; 9]`, `default_executable(&self) -> Option<&'static str>`, `is_cli(&self) -> bool`, `supports_mcp(&self) -> bool`, `supports_models(&self) -> bool`, `supports_usage(&self) -> bool`, `supports_transcription(&self) -> bool`, `default_api_key_env(&self) -> Option<&'static str>`, `pricing_lookup_keys(&self, model: &str) -> Vec<String>` (Antigravity uses `["gemini/<model>", "<model>"]`).
- Typed execution & policy structs:
  - `pub enum ToolPolicyPreset { NoTools, WebSearch }` (defined in `src/core/types.rs` and re-exported by `src/policy/` in `p2-02`).
  - `Effort` (`None`, `Low`, `Medium`, `High`, `XHigh`, `Max`) with `pub fn as_str(&self) -> &'static str` (`"none"`, `"low"`, `"medium"`, `"high"`, `"xhigh"`, `"max"`) and `impl std::str::FromStr for Effort`.
  - `PermissionMode` (`None`, `Ask`), `PermissionPolicy` (`Cancel`, `Allow`, `Reject`), `PermissionOptionKind` (`AllowOnce`, `AllowAlways`, `RejectOnce`, `RejectAlways`, `Other(String)`), `PermissionOption { pub id: String, pub kind: PermissionOptionKind, pub name: String }`, `PermissionPrompt { pub tool_call_id: String, pub title: String, pub kind: Option<String>, pub options: Vec<PermissionOption>, pub raw_input: Option<serde_json::Value> }`, `PermissionDecision` (`Cancelled`, `Selected(String)`), `select_permission_option(policy, offered) -> PermissionDecision` (proving `AgentDriverPolicy.lean:permission_policy_only_selects_offered`).
  - `PlanEntry { pub content: String, pub priority: String, pub status: String }`.
  - `McpServer { name: String, server_type: Option<String>, command: String, args: Vec<String>, env: ChildEnvironment }` (redacted `Debug`).
  - `CursorApiOptions { repository_url: Option<String>, starting_ref: Option<String>, work_on_current_branch: Option<bool>, auto_create_pr: Option<bool> }`.
  - `AuthCoordinationPolicy` (`SharedWriterUnverified` [Default], `NokoExclusive`, `VerifiedVendorLock { lock_rel_path: String }`).
  - `SessionConfig { vendor: Vendor, protocol_version: String, model: Option<String>, system_prompt: Option<String>, working_dir: Option<PathBuf>, executable: Option<String>, arguments: Vec<String>, env: EnvMap, extra_env: ChildEnvironment, base_url: Option<String>, provider_name: Option<String>, api_key_env: Option<String>, effort: Option<Effort>, web_search: bool, tool_policy_preset: Option<ToolPolicyPreset>, permissions: PermissionMode, mcp_servers: Vec<McpServer>, vendor_session_id: Option<String>, retry: RetryPolicy, cursor_api: Option<CursorApiOptions>, codex_auth_coordination: AuthCoordinationPolicy }`.
  - `ImageInput { mime_type: String, data_base64: Option<String>, local_path: Option<PathBuf> }`.
  - `TurnInput { prompt: String, images: Vec<ImageInput>, output_schema: Option<serde_json::Value>, model_override: Option<String>, effort_override: Option<Effort> }`.
  - `Usage { input_tokens: Option<u64>, output_tokens: Option<u64>, cached_input_tokens: Option<u64>, context_used: Option<u64>, context_window: Option<u64>, cost_usd: Option<f64> }`.
  - `TurnResult { result_text: String, vendor_session_id: Option<String>, usage: Option<Usage>, stop_reason: String }`.
  - `AgentEvent` (`TextDelta(String)`, `ThinkingDelta(String)`, `ResponseSnapshot(String)`, `ToolCall { id, title, kind, status, location, input, output }`, `Plan(Vec<PlanEntry>)`, `Usage(Usage)`, `Warning(String)`).
  - `RetryPolicy { max_attempts: u32, initial_delay_ms: u64, max_delay_ms: u64 }` with `clamped()` (`max_attempts` in `1..=10`, delays in `0..=60_000`, `max_delay_ms >= initial_delay_ms`).
- Typed error hierarchy (`thiserror`):
  - `HomeKeptReason` (`UntrustedSource`, `CoordinationUnavailable`, `LockFailed`, `WriteFailed`, `DurabilityUnconfirmed`, `DestinationConflict`).
  - `CodexError` (`HomeKept { dir: PathBuf, reason: HomeKeptReason }`, `InvalidParams(String)`, `AuthFileNotFound(PathBuf)`, `Transport(String)`, `Protocol { code: i64, message: String }`, `EphemeralDead`, `Closed`).
  - `AgentError` (`UnsupportedProtocolVersion(String)`, `EnvNotProvided`, `EnvConflict { canonical: String, legacy: String }`, `InvalidParams(String)`, `UnsupportedCapability { code: i64, message: String }`, `InterruptUnsupported`, `Cancelled`, `CloseTimeout`, `Process(String)`, `Transport { code: i64, message: String, unknown_outcome: bool }`, `Codex(#[from] CodexError)`, `Protocol { code: i64, message: String }`, `Internal(String)`), with helper `fn codex_home_kept(&self) -> Option<(&Path, HomeKeptReason)>` so `HomeKept` always propagates unwrapped.

### 3.4 Environment Resolution (`crates/ai-agents/noko-ai-agents/src/env.rs`)

- All legacy `RIELA_*`, `VEMNA_*`, and read-only `agent-gateway` cache constants live strictly inside `env.rs`.
- `RESERVED_RUNTIME_ENV_VARS: [&str; 18]` (the 6 `NOKO_*`, 6 `RIELA_*`, 6 `VEMNA_*` names matching `AgentDriverPolicy.lean:87-90`) and `pub fn is_reserved_runtime_env(name: &str) -> bool`.
- `pub fn resolve_with_legacy<'a>(env: &'a EnvMap, canonical: &str, legacy: &str) -> Result<Option<&'a str>, AgentError>`: fails closed with `AgentError::EnvConflict` when both are non-empty and unequal; returns canonical or legacy otherwise.
- `pub fn resolve_vendor_executable(vendor: Vendor, explicit: Option<&str>, env: &EnvMap) -> Result<String, AgentError>`: checks explicit override -> canonical/legacy env override (`NOKO_ANTIGRAVITY_AGENT_EXECUTABLE` / `RIELA_ANTIGRAVITY_AGENT_EXECUTABLE`, `NOKO_CURSOR_CLI_AGENT_EXECUTABLE` / `RIELA_CURSOR_CLI_AGENT_EXECUTABLE`, etc.) -> `vendor.default_executable()`.
- `pub fn resolve_pricing_cache_dirs(env: &EnvMap) -> Option<(PathBuf, PathBuf)>`: returns `(primary_dir, legacy_readonly_dir)` where base is absolute `XDG_CACHE_HOME` else `<HOME>/Library/Caches` (macOS) / `<HOME>/.cache` (Linux), primary is `<base>/noko-ai-agents`, legacy read-only fallback is `<base>/agent-gateway`. Never calls `std::env`.

### 3.5 Executor & Consumer Trait Seams (`crates/ai-agents/noko-ai-agents/src/executor.rs`)

All dyn-compatible async traits use `pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;` (zero `async-trait`):
- `EventSink`: `fn emit<'a>(&'a self, event: AgentEvent) -> BoxFuture<'a, Result<(), AgentError>>`.
- `ClientHandle`: `fn request_permission<'a>(&'a self, cancel: CancellationToken, prompt: PermissionPrompt) -> BoxFuture<'a, PermissionDecision>`.
- `Session`: `fn prompt<'a>(&'a mut self, cancel: CancellationToken, input: TurnInput, sink: &'a dyn EventSink) -> BoxFuture<'a, Result<TurnResult, AgentError>>`, `fn interrupt(&mut self) -> BoxFuture<'_, Result<(), AgentError>>`, `fn vendor_session_id(&self) -> Option<&str>`, `fn close(&mut self) -> BoxFuture<'_, Result<(), AgentError>>`.
- `Executor`: `fn open_session<'a>(&'a self, config: SessionConfig, client: Arc<dyn ClientHandle>) -> BoxFuture<'a, Result<Box<dyn Session>, AgentError>>`.
- `ReadinessParams { vendor: Vendor, protocol_version: String, executable: Option<String>, api_key_env: Option<String>, env: EnvMap }`, `ReadinessDetail` (`UnsupportedVersion`, `MissingExecutable`, `MissingCredential`), `ReadinessStatus` (`Ready`, `Unavailable(ReadinessDetail)`), `ReadinessChecker` trait + `DefaultReadinessChecker` (checks `protocol_version == "1.0"` FIRST, then CLI executable search over non-empty `EnvMap["PATH"]` entries or API key non-empty presence without exposing value).
- `ProcessRunner`, `ProcessSpawner`, `HttpTransport`, `PrivateStorage`, and `#[cfg(unix)] AclProbe` + `FsafeAclProbe` consumer seams for Wave 2–3 drivers.
- `ScriptedExecutor` / `ScriptedSession` deterministic test double (supports scripted events, permission prompts, delays, cancellations, and scripted close errors including `CodexError::HomeKept`) for Wave 2 (`p2-05`) and Wave 4 (`p2-10`).

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - Do NOT enable `zeroize`'s `derive` feature; use `zeroize::Zeroizing<String>` directly.
  - Do NOT call `std::env::*` in `crates/ai-agents/noko-ai-agents/src/**` (not even in `#[cfg(test)]`); `noko-archtest` fails on any match under `crates/**/src`.
  - `EnvMap::new()` (empty map) is VALID; only missing env at builder/FFI seams returns `EnvNotProvided` (`AgentDriverPolicy.lean:83-85`).
  - `DefaultReadinessChecker` MUST ignore empty `PATH` segments (e.g., `"::/usr/bin:"` must NOT search CWD `.`).
  - Never include `"gateway"` in any `AgentError` Display string, package description, or public doc prose; confine `"agent-gateway"` strictly to `env.rs` cache fallback.
- **Test cases (`crates/ai-agents/noko-ai-agents/tests/core_contracts.rs`)**:
  - `proptest` over all 9 `Vendor` values -> `from_str(v.as_str()) == Ok(v)`, `supports_mcp => is_cli`, `supports_models == !is_cli`, exact counts (4 CLI, 5 API, 9 total, zero OpenCode).
  - `proptest` over `select_permission_option(policy, offered)` -> `Cancel` always returns `Cancelled`; `Selected(id)` always belongs to `offered` with matching allow/reject kind (`AgentDriverPolicy.lean:115-133`).
  - `SecretString` and `ChildEnvironment` -> `Debug`, `Display`, and `serde_json::to_string` emit `"[REDACTED]"` and never contain secret bytes.
  - `resolve_with_legacy` -> matching canonical+legacy succeeds; distinct non-empty values return `EnvConflict`; empty canonical falls back to legacy.
  - `DefaultReadinessChecker` -> bad protocol version returns `Unavailable(UnsupportedVersion)` even when binary/key missing; CLI executable lookup ignores empty `PATH` segments; API key presence checks non-empty without leaking secret.
  - `ScriptedExecutor` -> delivers scripted events, triggers permission callback, and surfaces `CodexError::HomeKept` unwrapped on `close()`.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo check --workspace --all-targets --locked` -> proves offline lockfile integrity and both new crates compile cleanly.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-ai-agents -p noko-ai-agents-cli -- --check` -> proves formatting is clean.
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-ai-agents -p noko-ai-agents-cli --all-targets --locked -- -D warnings` -> proves zero clippy warnings.
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-ai-agents --test core_contracts --locked` -> proves unit and `proptest` core contract suites pass.
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest --locked` -> proves live workspace boundaries pass with both new crates registered.

### Completion Criteria

- [x] Root `Cargo.toml` wires `"crates/ai-agents/*"` and `"bins/*"`, appends both crates to `default-members`, preserves build profiles verbatim, and updates `Cargo.lock` strictly offline.
- [x] `crates/ai-agents/noko-ai-agents/Cargo.toml`, `bins/noko-ai-agents/Cargo.toml`, stub `bins/noko-ai-agents/src/main.rs`, frozen module tree, `core/`, `env.rs`, and `executor.rs` are implemented with every `.rs` file `< 1000` lines.
- [x] All 5 verification commands exit `0`; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-29
- **Status**: Planned (Wave 1 child plan authored for `IMPL-02`).
- **Notes**: Ready for execution.

### Session: 2026-11-29 (implementation)
- **Status**: Implementation complete; formal review remains pending.
- **Completed**: Workspace and offline lockfile wiring, frozen module stubs, core contracts, environment resolution, executor seams, and core contract tests.
- **Verification**: All five section 5 commands exited 0; core contracts passed 10 tests and architecture checks passed 13 tests. Nextest marked one architecture test leaky. Complete final logs are in `tmp/impl-02-p2-aiagents/p2-01-workspace-core-contracts/` with `-final2-verification.log` suffix.
- **Notes**: The predeclared downstream dependencies generate Cargo unused-dependency warnings. Dependent plans and formal reviews remain pending.

### Session: 2026-11-29 (test integrity revision P2-01-TI-001)
- **Completed**: Strengthened the readiness test with temporary executable and non-executable fixtures, restored CWD via a drop guard, and covered empty and populated PATH, executable permissions, and protocol-first precedence.
- **Verification**: All five section 5 commands exited 0 on the revised source; core contracts passed 10 tests and architecture checks passed 13 tests. Complete logs: `tmp/impl-02-p2-aiagents/p2-01-workspace-core-contracts/ti001-check.log`, `ti001-fmt.log`, `ti001-clippy.log`, `ti001-core.log`, and `ti001-archtest.log` in the same directory.
- **Review**: Independent re-review remains pending.

### Session: 2026-11-29 (integration review revision)
- **Completed**: Resolved IMPL02-W1-ENV-VENDOR-ALIASES for all four CLI vendors and IMPL02-W1-SCRIPTED-PERMISSION-CANCEL by completing cooperative permission cleanup before returning cancellation. Added regression coverage for aliases, conflicts, precedence, cleanup, and suppressed later events.
- **Verification**: All five section 5 commands exited 0; core contracts passed 12 tests and architecture checks passed 13 tests. Complete logs are `tmp/impl-02-p2-aiagents/p2-01-workspace-core-contracts/revision-check.log`, `revision-fmt.log`, `revision-clippy.log`, `revision-core.log`, and `revision-archtest.log` in the same directory.
- **Review**: Independent re-review remains pending.
