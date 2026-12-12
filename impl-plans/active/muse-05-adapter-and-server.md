# Muse ACP Adapter and Server SDK Worker Wiring Plan

**Plan ID**: `muse-05-adapter-and-server`
**Status**: Ready
**Design Reference**: `design-docs/specs/design-muse-acp-and-unified-usage.md` (§2.2, §2.3)
**Created**: 2026-12-13
**Last Updated**: 2026-12-13

## Related Plans
- **Depends On**: `impl-plans/active/muse-01-workflow-catalog-enums.md`, `impl-plans/active/muse-04-unified-usage.md`
- **Next (Wave 5, Parallel)**: `impl-plans/active/muse-06-composition-wiring.md`, `impl-plans/active/muse-07-formal-policy-vectors.md`

## Intent and Context
Wire `MuseAcp` into `crates/services/noko-adapter` (so workflow agent nodes authored with `muse-acp-agent` / `museAcpAgent` route cleanly to `Vendor::MuseAcp`) and `crates/services/noko-server` (`SdkWorkerKind::Muse` + `SdkWorkerGrant::muse_acp(...)` dispatching through `ConfinedAcpExecutor` with `AcpBackend::Muse`).

### Explicit Non-Goals
- Do NOT modify `crates/services/noko-plugin/src/catalog/data.rs` or `crates/tooling/noko-parity/` (`BUILTIN_WORKFLOW_IDS` remains 70 entries per accepted design).
- Do NOT modify `noko-ai-agents`, `src/composition`, `formal/`, `Cargo.toml`, `Cargo.lock`, `.gitleaks.toml`, or `testdata/audit/signoff.toml`.

## Modules and Pinned Contracts

### 1. Agent Adapter (`noko-adapter`)

#### `crates/services/noko-adapter/src/agent.rs`
**Status**: NOT_STARTED
Imitate `AgentBackend::KiroAcp` in `crates/services/noko-adapter/src/agent.rs:8-125`.
```rust
pub enum AgentBackend {
    // ... existing variants ...
    MuseAcp,
}
```
- `vendor(self)` => `Vendor::MuseAcp`
- `resumes_vendor_session(self)` => `true` (not in `OpenCodeAcp | PiRpc`)
- `label(self)` => `"Muse ACP"`
- `FromStr`: `"museAcpAgent" => Ok(Self::MuseAcp)`

#### `crates/services/noko-adapter/src/agent_routes.rs`, `vendor_options.rs`, `rendering.rs`
**Status**: NOT_STARTED
Imitate `KiroAcp` in `agent_routes.rs:44-58,234-240`, `vendor_options.rs:60-67`, and `rendering.rs:66-79`.
- `agent_routes::agent_backend`: `Backend::MuseAcpAgent => AgentBackend::MuseAcp`.
- `agent_routes`: reject authored `effort` for `AgentBackend::MuseAcp` (grouped with `KiroAcp | OpenCodeAcp | PiRpc`). Allow session resume (unlike `OpenCodeAcp`/`PiRpc`).
- `vendor_options::sandbox_arguments`: map `AgentBackend::MuseAcp` alongside `CursorAcp | KiroAcp | OpenCodeAcp` to `["--sandbox", "read-only" | "workspace-write"]` and reject `DangerFullAccess`.
- `rendering::deliverable`: include `AgentBackend::MuseAcp` in system-prompt folding (`"{system}\n\n{prompt}"`).

#### `crates/services/noko-adapter/tests/agent_routes.rs`
**Status**: NOT_STARTED
Imitate `KiroAcp` / `OpenCodeAcp` route tests in `crates/services/noko-adapter/tests/agent_routes.rs:40-46,145-165`.

### 2. Server Built-in SDK Worker (`noko-server`)

#### `crates/services/noko-server/src/builtin_execution/sdk_worker.rs`
**Status**: NOT_STARTED
Imitate `SdkWorkerKind::Kiro` and `SdkWorkerGrant::kiro_acp` in `crates/services/noko-server/src/builtin_execution/sdk_worker.rs:14-69,118-138,216-240`.
```rust
pub enum SdkWorkerKind {
    // ... existing variants ...
    Muse,
}
impl SdkWorkerGrant {
    pub fn muse_acp(
        workflow_id: WorkflowId,
        launcher: std::path::PathBuf,
        cwd: std::path::PathBuf,
        timeout: Duration,
        max_prompt_bytes: usize,
        max_output_bytes: usize,
    ) -> Self;
}
```
- `from_id("noko/muse-sdk-worker") => Some(Self::Muse)`; `id()` => `"noko/muse-sdk-worker"`; `provider()` => `"muse"`; `backend()` => `"museAcpAgent"`.
- In `authorizes`: include `SdkWorkerKind::Muse` with `Cursor | Kiro | OpenCode | Pi` for `acp_launcher` check (`is_absolute`, `cwd.is_dir`, `safe_acp_launcher`), `base_url.is_none()`, empty `credential` (same as `Cursor | Kiro`), non-empty `default_model`, and `models.contains(&default_model)`.

#### `crates/services/noko-server/src/builtin_execution/sdk_worker/config.rs` and `transport.rs`
**Status**: NOT_STARTED
- `config.rs`: include `SdkWorkerKind::Muse` alongside `Cursor | Kiro | OpenCode | Pi` for rejecting `maxTokens`/`systemPromptTemplate` and defaulting omitted `model` to `grant.default_model`.
- `transport.rs`: include `SdkWorkerKind::Muse` alongside `Cursor | Kiro | OpenCode` constructing `ConfinedAcpExecutor::new(AcpBackend::Muse, ...)` with `.with_muse_allowed_model(config.model.clone())`, mapping `Vendor::MuseAcp`, omitting `KEY` env / `api_key_env` / `tool_policy_preset`, and setting `permissions: PermissionMode::None`.

#### `crates/services/noko-server/src/builtin_execution/command_tests/sdk_dispatch_tests.rs` and `tests/p7_sdk_grants.rs`
**Status**: NOT_STARTED
Imitate the Kiro ACP grant & dispatch tests (`sdk_dispatch_tests.rs:442-486`, `p7_sdk_grants.rs:220-275`).

## Key Pitfalls and What Not To Do
- **Model grant on `SdkWorkerKind::Muse`**: Call `.with_muse_allowed_model(config.model.clone())` on `ConfinedAcpExecutor` in `transport.rs` so host-granted concrete models pass `muse::resolve_startup_model` and ungranted models fail closed.
- **Credential rule**: `SdkWorkerKind::Muse` does NOT inject `OPENROUTER_API_KEY` or `NOKO_SDK_WORKER_KEY`; `authorizes` requires `self.credential.expose_secret().is_empty()` just like `Cursor` and `Kiro`.
- **Line limits**: Keep all touched `.rs` files strictly `< 1000` lines.

## Test Matrix
- `noko-adapter`:
  - `"museAcpAgent".parse::<AgentBackend>()` -> `Ok(AgentBackend::MuseAcp)` with `vendor() == Vendor::MuseAcp`, `label() == "Muse ACP"`, `resumes_vendor_session() == true`.
  - `agent_backend(&Backend::MuseAcpAgent)` -> `AgentBackend::MuseAcp`; authored `effort` -> rejected; `agentSandbox: "read-only"` / `"workspace-write"` -> `["--sandbox", ...]`; `DangerFullAccess` -> rejected; system prompt folded into prompt.
- `noko-server`:
  - `SdkWorkerGrant::muse_acp(...)` authorizes valid workflow/launcher/models and rejects missing/unsafe launcher, non-empty credential, non-empty `base_url`, or ungranted model (`p7_sdk_grants.rs`).
  - Mock launcher dispatch for `noko/muse-sdk-worker` executes ACP v1 prompt and returns bounded output (`sdk_dispatch_tests.rs`).

## Module Status

| Module | File Path | Status | Tests |
|---|---|---|---|
| Adapter backend enum | `crates/services/noko-adapter/src/agent.rs` | NOT_STARTED | unit |
| Adapter routes & options | `crates/services/noko-adapter/src/agent_routes{,.rs,/vendor_options.rs,/rendering.rs}` | NOT_STARTED | `agent_routes` |
| Adapter route tests | `crates/services/noko-adapter/tests/agent_routes.rs` | NOT_STARTED | nextest |
| Server SdkWorkerKind/Grant | `crates/services/noko-server/src/builtin_execution/sdk_worker.rs` | NOT_STARTED | `p7_sdk_grants` |
| Server worker config/transport | `crates/services/noko-server/src/builtin_execution/sdk_worker/{config,transport}.rs` | NOT_STARTED | `sdk_dispatch_tests` |
| Server tests | `sdk_dispatch_tests.rs`, `tests/p7_sdk_grants.rs` | NOT_STARTED | nextest |

## Verification Commands
```bash
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-05-adapter-and-server" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-05-adapter-and-server/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-adapter --lib --test agent_routes
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-05-adapter-and-server" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-05-adapter-and-server/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-server --lib -E 'test(sdk_dispatch) or test(sdk_worker)'
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-05-adapter-and-server" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-05-adapter-and-server/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-server --test p7_sdk_grants
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-05-adapter-and-server" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-05-adapter-and-server/build" mise exec -- cargo clippy -p noko-adapter -p noko-server --all-targets -- -D warnings
CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko-adapter -p noko-server -- --check
```
Expected evidence: all five commands exit `0` with non-zero executed test counts in `noko-adapter` (`--lib` and `agent_routes`), `noko-server --lib` (`sdk_dispatch`/`sdk_worker`), and `noko-server::p7_sdk_grants`, zero clippy warnings, and zero fmt diffs.

## Completion Criteria
- [ ] `AgentBackend::MuseAcp` wired and tested in `noko-adapter`
- [ ] `SdkWorkerKind::Muse` and `SdkWorkerGrant::muse_acp` wired and tested in `noko-server`
- [ ] All touched `.rs` files remain strictly `< 1000` lines with zero `unsafe` and zero `std::env`
- [ ] All verification commands pass with exit code `0`

## Progress Log
- Pending implementation.
