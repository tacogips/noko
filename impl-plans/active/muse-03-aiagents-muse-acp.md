# Muse ACP Driver, Vendor Capabilities, and Process-Group Drop Guards Plan

**Plan ID**: `muse-03-aiagents-muse-acp`
**Status**: In Progress
**Design Reference**: `design-docs/specs/design-muse-acp-and-unified-usage.md` (§2.1, §2.2, §3.1, §3.4, §5.1, §5.2)
**Created**: 2026-12-13
**Last Updated**: 2026-12-13

## Related Plans
- **Depends On**: `impl-plans/active/muse-01-workflow-catalog-enums.md`
- **Next (Wave 3)**: `impl-plans/active/muse-04-unified-usage.md`

## Intent and Context
Implement the first-class `Vendor::MuseAcp` (`"muse-acp"`) driver inside `crates/ai-agents/noko-ai-agents` on top of `src/driver/acp_external/`, wire its capabilities, readiness, CLI launcher env vars, `MultiVendorExecutor` dispatch, and `ParityOverrides`, and provide a shared zero-`unsafe` armed `ProcessGroupGuard` drop guard in `src/driver/proc/` used by `StreamingChild`, `LineExchange`, `codex::appserver::read_rate_limits`, and (in Wave 3) `utilities::usage::runner`.

### Explicit Non-Goals
- Do NOT edit `crates/ai-agents/noko-ai-agents/src/utilities/usage/` or `src/cli/commands.rs` (owned by Wave 3 `muse-04-unified-usage`).
- Do NOT edit `crates/ai-agents/noko-ai-agents/tests/acp_external.rs` (already 997 lines; place new Muse ACP tests in `tests/muse_acp.rs`).
- Do NOT modify `noko-adapter`, `noko-server`, `src/composition`, `formal/`, `Cargo.toml`, `Cargo.lock`, `.gitleaks.toml`, or `testdata/audit/signoff.toml`.
- Do NOT invoke real `/opt/homebrew/bin/muse` network APIs or access real user credentials in tests.

## Modules and Pinned Contracts

### 1. Core Vendor, Env, Presets, and Parity Overrides

#### `crates/ai-agents/noko-ai-agents/src/core/vendor.rs`
**Status**: IMPLEMENTED
Imitate `Vendor::OpenCodeAcp` / `KiroAcp` in `crates/ai-agents/noko-ai-agents/src/core/vendor.rs:5-109`.
- Add `Vendor::MuseAcp` immediately after `OpenCodeAcp`; update `Vendor::ALL: [Self; 14]`.
- `as_str()` => `"muse-acp"`; `default_executable()` => `Some("muse")`; `is_cli()` => `true`.
- `supports_mcp()` => `false`; `supports_models()` => `false`; `supports_transcription()` => `false`; `default_api_key_env()` => `None`.
- Update `supports_usage(&self) -> bool` to:
  `matches!(self, Self::ClaudeCode | Self::Codex | Self::Antigravity | Self::Gemini | Self::KiroAcp | Self::MuseAcp)`.
  (Keep `Vendor::Gemini.is_cli() == false` and `Vendor::Gemini.default_executable() == None`.)

#### `crates/ai-agents/noko-ai-agents/src/env.rs`
**Status**: IMPLEMENTED
Imitate `resolve_vendor_executable` in `crates/ai-agents/noko-ai-agents/src/env.rs:52-88`.
- For `Vendor::MuseAcp`, check `env.get("NOKO_MUSE_AGENT_EXECUTABLE")` (non-empty) before falling back to `Vendor::MuseAcp.default_executable()` (`"muse"`). No legacy `RIELA_*` alias.

#### `crates/ai-agents/noko-ai-agents/src/policy/presets.rs`
**Status**: IMPLEMENTED
Imitate `supports_preset` in `crates/ai-agents/noko-ai-agents/src/policy/presets.rs:22-38`.
- Add `Vendor::MuseAcp => Backend::MuseAcpAgent`.

#### `crates/ai-agents/noko-ai-agents/src/parity_overrides.rs`
**Status**: IMPLEMENTED
Imitate `opencode`/`kiro` in `crates/ai-agents/noko-ai-agents/src/parity_overrides.rs:16-119`.
- Add `pub muse: Option<LauncherOverride>` to `ParityOverrideInputs` and private `muse: Option<LauncherOverride>` + `pub fn muse(&self) -> Option<&LauncherOverride>` to `ParityOverrides`, validated under `has_overrides` and absolute-path checks.

### 2. Shared Drop-Safe Process-Group Guard

#### `crates/ai-agents/noko-ai-agents/src/driver/proc/mod.rs` and `spawn.rs`
**Status**: IMPLEMENTED
Imitate `StreamingChild` in `crates/ai-agents/noko-ai-agents/src/driver/proc/spawn.rs:17-47`.
```rust
pub(crate) struct ProcessGroupGuard { /* child: Child, pgid: Option<u32>, armed: bool */ }
impl ProcessGroupGuard {
    pub(crate) fn new(child: Child, pgid: Option<u32>) -> Self;
    pub(crate) fn pgid(&self) -> Option<u32>;
    pub(crate) fn child_mut(&mut self) -> &mut Child;
    pub(crate) fn disarm(&mut self);
}
```
- `impl Drop for ProcessGroupGuard`: if `self.armed`, on `#[cfg(unix)]` send `rustix::process::kill_process_group(pid, Signal::KILL)` (zero `unsafe`) and call `let _ = self.child.start_kill()`.
- Export `ProcessGroupGuard` from `driver/proc/mod.rs` and reuse it in `run_streaming_lines` (replacing private `StreamingChild`).

#### `crates/ai-agents/noko-ai-agents/src/driver/lineexchange/mod.rs`
**Status**: IMPLEMENTED
- Wrap `(child, pgid)` in `ProcessGroupGuard` immediately after `spawn_piped_group`, disarming only after `child.wait()` completes in `stop()`/`close()`.

#### `crates/ai-agents/noko-ai-agents/src/driver/codex/appserver.rs`
**Status**: IMPLEMENTED
- In `read_rate_limits` (`appserver.rs:81-200`), wrap `(child, pgid)` in `ProcessGroupGuard` immediately after `spawn_piped_group` and disarm only after child reaping completes, so dropping `read_rate_limits` on an outer timeout kills the entire `codex app-server` process group.

### 3. Muse ACP Submodule (`acp_external/muse.rs`) and Executor Wiring

#### `crates/ai-agents/noko-ai-agents/src/driver/acp_external/muse.rs` (NEW)
**Status**: IMPLEMENTED
Imitate `crates/ai-agents/noko-ai-agents/src/driver/acp_external/opencode.rs` for concise structure.
```rust
pub const DEFAULT_MODEL_PLACEHOLDER: &str = "muse";

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ModelSelection {
    AgentDefault,
    Concrete(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MuseLaunchPlan {
    pub argv: Vec<String>,
    pub resolved_model: ModelSelection,
    pub no_session_log: bool,
}

pub fn resolve_startup_model(
    config_model: Option<&str>,
    arg_model: Option<&str>,
    allowed_model: Option<&str>,
) -> Result<ModelSelection, AgentError>;

pub fn build_launch_plan(
    arguments: &[String],
    config_provider: Option<&str>,
    config_model: Option<&str>,
    allowed_model: Option<&str>,
    vendor_session_id: Option<&str>,
    session_reuse: bool,
) -> Result<MuseLaunchPlan, AgentError>;
```
- **Strict allowlist on `arguments`** (after `acp_external/mod.rs` strips optional leading `["--sandbox", "read-only" | "workspace-write"]`):
  - `--provider <PROVIDER>`: strictly `"echo" | "meta" | "local"`. Reject duplicates, empty/unknown values, or specifying both `config_provider` and `--provider`.
  - `--model <MODEL>`: validated trimmed non-empty, `1..=256` bytes, no NUL or ASCII control chars, not starting with `'-'`. Reject duplicate `--model`.
  - `--no-session-log`: boolean flag; reject duplicates; reject if `vendor_session_id.is_some()` or `session_reuse == true`.
  - Any other flag or positional token (including `--disable-sandbox`, `--trust-workspace`) -> `Err(AgentError::InvalidParams(...))`.
- **Unified `resolve_startup_model` rules (DESIGN-MUSE-PLACEHOLDER-ARGV)**:
  - Validate any supplied model string from either channel (`config_model` or `arg_model`).
  - Classify `"muse"` as `ModelSelection::AgentDefault` identically in BOTH channels.
  - Reconcile channels: `(None, None)` -> `AgentDefault`; one channel -> that selection; both equal -> that selection; any mismatch (two distinct concrete IDs OR one concrete ID paired with `"muse"`) -> `Err(AgentError::InvalidParams("conflicting Muse ACP model options"))`.
  - Enforce host model grant BEFORE spawn: `AgentDefault` is always admitted; `Concrete(id)` requires `Some(id.as_str()) == allowed_model` whenever `allowed_model.is_some()`, else `Err(AgentError::InvalidParams("Muse ACP model is not granted"))`.
- **Canonical argv order**: `["acp"]`, then optional `["--provider", p]`, then optional `["--model", m]` (ONLY for `ModelSelection::Concrete(m)` — NEVER literal `--model muse`), then optional `["--no-session-log"]`.

#### `crates/ai-agents/noko-ai-agents/src/driver/acp_external/mod.rs` and `setup.rs`
**Status**: IMPLEMENTED
Imitate `AcpBackend::OpenCode` / `Kiro` in `acp_external/mod.rs` and `acp_external/setup.rs`.
- Add `pub mod muse;` and `AcpBackend::Muse`.
- Add `muse_allowed_model: Option<String>` and `pub fn with_muse_allowed_model(mut self, model: String) -> Self` on `ConfinedAcpExecutor`.
- In `open_session`:
  - Pair `(AcpBackend::Muse, Vendor::MuseAcp)`.
  - For `AcpBackend::Muse`: delegate argument/provider/model/`--no-session-log` validation and argv construction to `muse::build_launch_plan(...)`, allowing `config.provider_name` ONLY for `AcpBackend::Muse`, forbidding any non-empty `config.extra_env`, permitting `config.vendor_session_id` when `valid_session_id(id)` and `!plan.no_session_log`, and passing `match &plan.resolved_model { Concrete(m) => Some(m.as_str()), AgentDefault => None }` to `setup::establish`.
  - Keep `acp_external/mod.rs` strictly `< 850` lines (well below 1000).
- In `acp_external/setup.rs`: map `AcpBackend::Muse => noko_modelcatalog::ExecutionBackend::MuseAcp`.

#### `crates/ai-agents/noko-ai-agents/src/driver/dispatch/mod.rs`, `cli/mod.rs`, and `cli/client.rs`
**Status**: IMPLEMENTED
- `driver/dispatch/mod.rs`: add `muse_acp: Option<ConfinedAcpExecutor>`, `pub fn with_muse_acp_launcher(mut self, muse: ConfinedAcpExecutor) -> Self`, propagate `acp_session_token_limit`, include `Vendor::MuseAcp` in the budgeted ACP vendor check, and fail closed with `AgentError::InvalidParams("Muse ACP confinement not configured")` when absent.
- `cli/mod.rs`: add `const MUSE_ACP_WORKING_DIR: &str = "NOKO_MUSE_ACP_WORKING_DIR";` and wire `("NOKO_MUSE_ACP_CONFINED_LAUNCHER", MUSE_ACP_WORKING_DIR)` identically to Cursor/Kiro/OpenCode (`UsageError` exit 2 on incomplete/invalid config).
- `cli/client.rs`: map `Vendor::MuseAcp => super::MUSE_ACP_WORKING_DIR`.

### 4. Tests

#### `crates/ai-agents/noko-ai-agents/tests/muse_acp.rs` (NEW), `tests/core_contracts.rs`, `tests/proc_lineexchange.rs`
**Status**: IMPLEMENTED
Imitate `crates/ai-agents/noko-ai-agents/tests/acp_external/opencode_acp.rs` for mock launcher ACP scripts.

## Key Pitfalls and What Not To Do
- **DO NOT emit `--model muse`**: Neither `config.model = Some("muse")` nor `config.arguments = ["--model", "muse"]` may ever emit `--model muse` or call `session/set_model("muse")`.
- **DO NOT touch `tests/acp_external.rs`**: It is 997 lines; adding lines risks crossing the 1000-line archtest limit. Put all Muse ACP integration tests in `tests/muse_acp.rs`.
- **DO NOT weaken `extra_env` isolation**: `AcpBackend::Muse` spawns with empty `EnvMap::new()` and empty `ChildEnvironment::new()`, rejecting any `config.extra_env`.
- **DO NOT leave `tests/core_contracts.rs` stale**: Update `vendor_capabilities_and_catalog_are_closed` expected list (14 vendors, 9 CLI vendors, `Vendor::MuseAcp.default_executable() == Some("muse")`, `Vendor::MuseAcp.supports_usage()`).

## Test Matrix (`tests/muse_acp.rs`, `tests/core_contracts.rs`, `tests/proc_lineexchange.rs`)
- `muse_acp` startup model & argv tests:
  - `config.model = Some("muse")` -> mock launcher receives exact argv `["acp"]`, no `--model`, no `session/set_model`.
  - `config.arguments = ["--model", "muse"]` (with `config.model = None` or `Some("muse")`) -> identical exact argv `["acp"]`, no literal `--model muse`, no `session/set_model`.
  - Host grant `with_muse_allowed_model("meta/llama-4")` + concrete model `"meta/llama-4"` via `config.model` OR `--model` -> admitted, argv `["acp", "--model", "meta/llama-4"]`, calls `session/set_model` when `session/new` advertises `models`.
  - Host grant + ungranted concrete model via `config.model` OR `--model` -> fails closed BEFORE spawn with `InvalidParams`.
  - Conflicting models (`config.model = Some("a")` + `["--model", "b"]`, AND `config.model = Some("a")` + `["--model", "muse"]`) -> fails closed BEFORE spawn with `InvalidParams`.
  - `--provider echo|meta|local` and `config.provider_name` -> canonical argv `["acp", "--provider", <p>, --model?, --no-session-log?]`; unknown provider, duplicate provider, `--disable-sandbox`, `--trust-workspace`, NUL/control/leading-dash -> rejected before spawn.
  - `--no-session-log` + `vendor_session_id: Some(...)` or `session_reuse: true` -> rejected before spawn.
- `muse_acp` ACP v1 lifecycle tests:
  - `initialize` -> `session/new` -> `session/prompt` streaming `agent_message_chunk` -> `end_turn` returns accumulated text and `vendor_session_id`.
  - `session/load` resume happy path when `loadSession: true`; fails closed with `RESUME_REFUSED_LOAD_SESSION` when `loadSession: false`.
  - Error RPC (`-32012`), invalid `stopReason`, frame/text limit overflow, permission deny/ask/`ShellReadonly`, cancellation (`session/cancel` + process-group cleanup).
  - `MultiVendorExecutor` unconfigured Muse fails closed; `DefaultReadinessChecker` checks `NOKO_MUSE_AGENT_EXECUTABLE` / `PATH` for `"muse"`.
- `proc_lineexchange` drop-guard tests:
  - Dropping `LineExchange` (or `ProcessGroupGuard`) while a child spawned a same-group background descendant terminates BOTH direct child and descendant without another async poll.

## Module Status

| Module | File Path | Status | Tests |
|---|---|---|---|
| Vendor catalog & usage cap | `crates/ai-agents/noko-ai-agents/src/core/vendor.rs` | IMPLEMENTED | `core_contracts` |
| Env & presets & parity | `src/{env,policy/presets,parity_overrides}.rs` | IMPLEMENTED | unit + `muse_acp` |
| Drop-safe ProcessGroupGuard | `src/driver/{proc/spawn,proc/mod,lineexchange/mod,codex/appserver}.rs` | IMPLEMENTED | `proc_lineexchange` |
| Muse ACP launch & validation | `src/driver/acp_external/muse.rs` | IMPLEMENTED | unit + `muse_acp` |
| ACP external & setup wiring | `src/driver/acp_external/{mod,setup}.rs` | IMPLEMENTED | `muse_acp` |
| Dispatch & CLI wiring | `src/driver/dispatch/mod.rs`, `src/cli/{mod,client}.rs` | IMPLEMENTED | `muse_acp` |
| Integration test suites | `tests/{muse_acp,core_contracts,proc_lineexchange}.rs` | IMPLEMENTED | nextest |

## Verification Commands
```bash
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-03-aiagents-muse-acp" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-03-aiagents-muse-acp/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-ai-agents --lib --test muse_acp --test core_contracts --test proc_lineexchange --test acp_external
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-03-aiagents-muse-acp" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-03-aiagents-muse-acp/build" mise exec -- cargo clippy -p noko-ai-agents --all-targets -- -D warnings
CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko-ai-agents -- --check
```
Expected evidence: all three commands exit `0`, every `muse_acp`, `core_contracts`, `proc_lineexchange`, and `acp_external` test passes, zero clippy warnings, zero fmt diffs, and every touched `.rs` file `< 1000` lines.

## Completion Criteria
- [x] `Vendor::MuseAcp`, `env.rs`, `policy/presets.rs`, and `parity_overrides.rs` updated
- [x] Shared `ProcessGroupGuard` armed across `StreamingChild`, `LineExchange`, and `codex::appserver::read_rate_limits`
- [x] `acp_external/muse.rs` implements strict allowlist and unified `resolve_startup_model` with zero literal `--model muse` emission
- [x] `AcpBackend::Muse`, `MultiVendorExecutor::with_muse_acp_launcher`, and `cli/{mod,client}.rs` wired
- [x] `tests/muse_acp.rs`, `tests/core_contracts.rs`, and `tests/proc_lineexchange.rs` pass with zero live network/credential access
- [x] Every touched `.rs` file `< 1000` lines, `#![forbid(unsafe_code)]`, zero `std::env` in library code

## Progress Log
- 2026-12-13: Implemented initial Muse vendor, ACP launch planning and routing, parity/CLI wiring, process-group guard, and focused unit/integration coverage. Cargo check passed; required nextest, clippy, format, and complete lifecycle coverage remain in progress. Review and finalization are deferred to subsequent workflow steps.

- 2026-12-13: Preliminary aggregate passed 99/99 and focused Muse suite passed 6/6 before additional overflow/cancellation tests. The new cancellation test fails consistently (1/1 on focused reproduction): the `session/cancel` notification is queued but can be discarded when connection close cancels its writer. `crates/sdk/noko-acp/src/conn.rs` is outside this plan's authorized paths; a delivery acknowledgment or other reliable authorized solution is needed. Logs: `tmp/muse-acp-and-unified-usage/muse-03-aiagents-muse-acp/muse-nextest-02.log` and `cancellation-repro-01.log`. The failing regression remains in place. Muse-specific permission/readonly coverage, full current-source aggregate, clippy and format rechecks remain outstanding.

- 2026-12-13: Resolved the cancellation delivery issue in scope by allowing an already-started, unfinished ACP prompt a bounded grace period to settle after `session/cancel`; the peer-observed cancellation regression passed. Added Muse resume, RPC error, invalid stop reason, frame/text overflow, readiness, dispatch, permission denial, and macOS read-only sandbox tests, including granted execute and denied edit. Final source: required nextest aggregate 106/106 passed (`nextest-final-03.log`), clippy exit 0 (`clippy-final-02.log`), fmt exit 0 (`fmt-final-03.log`); logs reside under `tmp/muse-acp-and-unified-usage/muse-03-aiagents-muse-acp/`. Formal review and workflow finalization remain pending.

- 2026-12-13: Repaired MUSE-03-HIGH-01 by retaining the ACP backend for prompt model validation and accepting the Muse placeholder only for AgentDefault. Direct default/concrete model and inproc Host regressions passed; final required nextest 107/107, clippy exit 0 and fmt exit 0. Logs: `tmp/muse-acp-and-unified-usage/muse-03-aiagents-muse-acp/review-high-01-{nextest,clippy,fmt}-final.log`. Independent review remains pending.
