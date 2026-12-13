# Muse ACP Adapter and Server SDK Worker Wiring Plan

**Plan ID**: `muse-05-adapter-and-server`
**Status**: In Progress (implementation verified; review pending)
**Design Reference**: `design-docs/specs/design-muse-acp-and-unified-usage.md` (§2.2, §2.3)
**Created**: 2026-12-13
**Last Updated**: 2026-12-13

## Related Plans
- **Depends On**: `impl-plans/active/muse-01-workflow-catalog-enums.md`, `impl-plans/active/muse-04-unified-usage.md`
- **Next (Wave 5, Parallel)**: `impl-plans/active/muse-06-composition-wiring.md`, `impl-plans/active/muse-07-formal-policy-vectors.md`

## Intent and Context
Wire `MuseAcp` into `crates/services/noko-adapter` (so workflow agent nodes authored with `muse-acp-agent` / `museAcpAgent` route cleanly to `Vendor::MuseAcp`) and `crates/services/noko-server` (`SdkWorkerKind::Muse` + `SdkWorkerGrant::muse_acp(...)` dispatching through `ConfinedAcpExecutor` with `AcpBackend::Muse`).

### Explicit Non-Goals
- Do NOT modify `noko-ai-agents`, `src/composition`, `formal/`, `Cargo.toml`, `Cargo.lock`, `.gitleaks.toml`, or `testdata/audit/signoff.toml`.
- Do NOT touch unrelated built-in catalog entries or the 66 D20 baseline entries in `crates/services/noko-plugin/src/catalog/data.rs` or `crates/tooling/noko-parity/src/inventory/riela_addons.rs`.
- Do NOT remove or alter the existing `#[ignore]` live smoke test in `crates/services/noko-server/tests/p7_sdk_grants.rs`.

## Modules and Pinned Contracts

### 1. Agent Adapter (`noko-adapter`)

#### `crates/services/noko-adapter/src/agent.rs`
**Status**: IMPLEMENTED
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
**Status**: IMPLEMENTED
Imitate `KiroAcp` in `agent_routes.rs:44-58,234-240`, `vendor_options.rs:60-67`, and `rendering.rs:66-79`.
- `agent_routes::agent_backend`: `Backend::MuseAcpAgent => AgentBackend::MuseAcp`.
- `agent_routes`: reject authored `effort` for `AgentBackend::MuseAcp` (grouped with `KiroAcp | OpenCodeAcp | PiRpc`). Allow session resume (unlike `OpenCodeAcp`/`PiRpc`).
- `vendor_options::sandbox_arguments`: map `AgentBackend::MuseAcp` alongside `CursorAcp | KiroAcp | OpenCodeAcp` to `["--sandbox", "read-only" | "workspace-write"]` and reject `DangerFullAccess`.
- `rendering::deliverable`: include `AgentBackend::MuseAcp` in system-prompt folding (`"{system}\n\n{prompt}"`).

#### `crates/services/noko-adapter/tests/agent_routes.rs`
**Status**: IMPLEMENTED
Imitate `KiroAcp` / `OpenCodeAcp` route tests in `crates/services/noko-adapter/tests/agent_routes.rs:40-46,145-165`.

### 2. Server Built-in SDK Worker (`noko-server`)

#### `crates/services/noko-server/src/builtin_execution/sdk_worker.rs`
**Status**: IMPLEMENTED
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
**Status**: IMPLEMENTED
- `config.rs`: include `SdkWorkerKind::Muse` alongside `Cursor | Kiro | OpenCode | Pi` for rejecting `maxTokens`/`systemPromptTemplate` and defaulting omitted `model` to `grant.default_model`.
- `transport.rs`: include `SdkWorkerKind::Muse` alongside `Cursor | Kiro | OpenCode` constructing `ConfinedAcpExecutor::new(AcpBackend::Muse, ...)` with `.with_muse_allowed_model(config.model.clone())`, mapping `Vendor::MuseAcp`, omitting `KEY` env / `api_key_env` / `tool_policy_preset`, and setting `permissions: PermissionMode::None`.

#### `crates/services/noko-server/src/builtin_execution/command_tests/sdk_dispatch_tests.rs` and `tests/p7_sdk_grants.rs`
**Status**: IMPLEMENTED (pending catalog registration & re-verification)
Imitate the Kiro ACP grant & dispatch tests (`sdk_dispatch_tests.rs:442-486`, `p7_sdk_grants.rs:220-275`).

### 3. Built-in Catalog Registration, Parity Inventory, and Pre-existing Server Dead-Code Cleanup (Amendment Round 1)

#### `crates/services/noko-plugin/src/catalog/data.rs` and `crates/services/noko-plugin/tests/catalog_resolution_contract.rs`
**Status**: IMPLEMENTED
Imitate `"noko/kiro-sdk-worker"`, `"noko/opencode-sdk-worker"`, and `"noko/pi-sdk-worker"` in `crates/services/noko-plugin/src/catalog/data.rs:6-55` and `crates/services/noko-plugin/tests/catalog_resolution_contract.rs:68-75,280-299`.
- In `catalog/data.rs`: insert `"noko/muse-sdk-worker"` in strict lexical order between `"noko/memory-update"` and `"noko/opencode-sdk-worker"`, updating `BUILTIN_WORKFLOW_IDS: [&str; 71]` and its doc comment (`70` -> `71`).
- In `tests/catalog_resolution_contract.rs`: add `"noko/muse-sdk-worker"` to `EXPECTED_BUILTINS: [&str; 71]` so `exact_plan_builtins_are_sorted_and_available_without_a_registry` passes.

#### `crates/tooling/noko-parity/src/inventory/riela_addons.rs`, `crates/tooling/noko-parity/tests/coverage_negative.rs`, and `testdata/parity/differences/node.toml`
**Status**: IMPLEMENTED
Imitate `"riela/opencode-sdk-worker"` and `"riela/pi-sdk-worker"` in `crates/tooling/noko-parity/src/inventory/riela_addons.rs:85,113-121` and `crates/tooling/noko-parity/tests/coverage_negative.rs:300-307`.
- In `riela_addons.rs`: add `"riela/muse-sdk-worker".to_owned()` to `additions` (Noko-only additions), update `all.len() != 71` (keeping `baseline.len() != 66` and `external.len() != 29` unchanged), and mention Muse in the doc comment on line 85.
- In `coverage_negative.rs`: update the synthetic `BUILTIN_WORKFLOW_IDS: [&str; 71]` fixture in `addon_catalog_reconciliation_fails_closed` to include `"noko/muse-sdk-worker"`.
- In `testdata/parity/differences/node.toml:25`: insert `\"noko/muse-sdk-worker\",` in lexical order between `\"noko/memory-update\",` and `\"noko/opencode-sdk-worker\",` in `DIFF-SWEEP2-LIST-ROOTS`.

#### `crates/services/noko-server/src/passkeys/storage.rs`
**Status**: IMPLEMENTED
- Remove the pre-existing unused `#[cfg(test)] pub(super) fn new(home: &Path, origin: &str)` helper at lines 164-167 (confirmed zero callers across the workspace) so `cargo clippy -p noko-adapter -p noko-server -p noko-plugin -p noko-parity --all-targets -- -D warnings` passes cleanly without suppressing lints or modifying production behavior.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 1)
Bounded checkpoint amendment addressing all three blockers reported by Wave 5 (`muse-05-adapter-and-server`, `previousCheckpointCommit: cb776c90e1879090cdd2a3c3aee0a95476b88173`):
1. **Blocker 1 (`crates/services/noko-plugin/src/catalog/data.rs`)**: `noko_plugin::resolution::PluginResolver` binary-searches `BUILTIN_WORKFLOW_IDS` to resolve `noko/muse-sdk-worker`, so canonical dispatch (`muse_acp_grant_routes_through_catalog_factory`) failed with `plugin resolution: built-in unavailable` while `catalog/data.rs` was excluded. **Decision**: Authorize exact paths `crates/services/noko-plugin/src/catalog/data.rs`, `crates/services/noko-plugin/tests/catalog_resolution_contract.rs`, `crates/tooling/noko-parity/src/inventory/riela_addons.rs`, `crates/tooling/noko-parity/tests/coverage_negative.rs`, and `testdata/parity/differences/node.toml` in `muse-05-adapter-and-server` `writePaths` to register `"noko/muse-sdk-worker"` as the 71st built-in (keeping the 66 D20 baseline entries unchanged) and add scoped `noko-plugin` and `noko-parity` verification commands. Composition-root allowlists (`src/composition/execution/{build,resolve}.rs`, `src/composition/execution_factory.rs`, `src/commands/workflow/db_helpers.rs`) are assigned solely to downstream `muse-06-composition-wiring`.
2. **Blocker 2 (`crates/services/noko-server/src/passkeys/storage.rs:165`)**: Pre-existing unused `#[cfg(test)] pub(super) fn new(...)` triggers `-D dead-code` under `cargo clippy -p noko-server --all-targets -- -D warnings`. **Decision**: Authorize `crates/services/noko-server/src/passkeys/storage.rs` in `muse-05-adapter-and-server` `writePaths` solely to delete the unused 4-line test-only helper.
3. **Blocker 3 (`crates/services/noko-server/tests/p7_sdk_grants.rs`)**: Pre-existing `#[ignore]` live smoke test calls `std::env::var`, which is permitted in integration tests under `tests/` (`AGENTS.md` and `noko-archtest` `EnvIsolation` prohibit `std::env` in library source `src/`). **Decision**: Clarify the acceptance criterion to require zero `std::env` in library source (`src/`) and zero newly added `std::env` calls in touched test files while preserving the existing `#[ignore]` smoke test untouched.

## Key Pitfalls and What Not To Do
- **Model grant on `SdkWorkerKind::Muse`**: Call `.with_muse_allowed_model(config.model.clone())` on `ConfinedAcpExecutor` in `transport.rs` so host-granted concrete models pass `muse::resolve_startup_model` and ungranted models fail closed.
- **Credential rule**: `SdkWorkerKind::Muse` does NOT inject `OPENROUTER_API_KEY` or `NOKO_SDK_WORKER_KEY`; `authorizes` requires `self.credential.expose_secret().is_empty()` just like `Cursor` and `Kiro`.
- **Line limits and env isolation**: Keep all touched `.rs` files strictly `< 1000` lines (`sdk_dispatch_tests.rs` is 941 lines and `catalog_resolution_contract.rs` is 930 lines — keep additions concise). Enforce zero `std::env` in library source (`src/`) and add zero new `std::env` calls in test files (leave the pre-existing `#[ignore]` live smoke test in `tests/p7_sdk_grants.rs` untouched).
- **Subprocess dispatch test parallelism**: If `noko-server --lib -E 'test(sdk_dispatch) or test(sdk_worker)'` hits transient Python startup contention under heavy parallel load, run with `--test-threads 4` and `--no-fail-fast` to confirm all 16 tests pass cleanly.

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
| Adapter backend enum | `crates/services/noko-adapter/src/agent.rs` | IMPLEMENTED | unit |
| Adapter routes & options | `crates/services/noko-adapter/src/agent_routes{,.rs,/vendor_options.rs,/rendering.rs}` | IMPLEMENTED | `agent_routes` |
| Adapter route tests | `crates/services/noko-adapter/tests/agent_routes.rs` | IMPLEMENTED | nextest |
| Server SdkWorkerKind/Grant | `crates/services/noko-server/src/builtin_execution/sdk_worker.rs` | IMPLEMENTED | `p7_sdk_grants` |
| Server worker config/transport | `crates/services/noko-server/src/builtin_execution/sdk_worker/{config,transport}.rs` | IMPLEMENTED | `sdk_dispatch_tests` |
| Server tests | `sdk_dispatch_tests.rs`, `tests/p7_sdk_grants.rs` | IMPLEMENTED | nextest |
| Built-in plugin catalog | `crates/services/noko-plugin/src/catalog/data.rs`, `tests/catalog_resolution_contract.rs` | IMPLEMENTED | `catalog_resolution_contract` |
| Parity addon inventory | `crates/tooling/noko-parity/src/inventory/riela_addons.rs`, `tests/coverage_negative.rs`, `testdata/parity/differences/node.toml` | IMPLEMENTED | `coverage_negative` |
| Server passkeys test cleanup | `crates/services/noko-server/src/passkeys/storage.rs` | IMPLEMENTED | clippy |

## Verification Commands
```bash
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-05-adapter-and-server" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-05-adapter-and-server/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-adapter --lib --test agent_routes
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-05-adapter-and-server" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-05-adapter-and-server/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-plugin --test catalog_resolution_contract
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-05-adapter-and-server" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-05-adapter-and-server/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-parity --test coverage_negative -E 'test(addon_catalog_reconciliation_fails_closed)'
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-05-adapter-and-server" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-05-adapter-and-server/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-server --lib --test-threads 4 -E 'test(sdk_dispatch) or test(sdk_worker)'
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-05-adapter-and-server" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-05-adapter-and-server/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-server --test p7_sdk_grants
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-05-adapter-and-server" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-05-adapter-and-server/build" mise exec -- cargo clippy -p noko-adapter -p noko-server -p noko-plugin -p noko-parity --all-targets -- -D warnings
CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko-adapter -p noko-server -p noko-plugin -p noko-parity -- --check
```
Expected evidence: all seven commands exit `0` with non-zero executed test counts in `noko-adapter` (`--lib` and `agent_routes`), `noko-plugin::catalog_resolution_contract`, `noko-parity::coverage_negative`, `noko-server --lib` (`sdk_dispatch`/`sdk_worker`, all 16 tests including `muse_acp_grant_routes_through_catalog_factory`), and `noko-server::p7_sdk_grants`, zero clippy warnings, and zero fmt diffs.

## Completion Criteria
- [x] `AgentBackend::MuseAcp` wired and tested in `noko-adapter`
- [x] `"noko/muse-sdk-worker"` registered in `noko-plugin` `BUILTIN_WORKFLOW_IDS` (`71`), `noko-parity` `riela_addons` additions, and `testdata/parity/differences/node.toml`, with `catalog_resolution_contract` and `coverage_negative` passing
- [x] `SdkWorkerKind::Muse` and `SdkWorkerGrant::muse_acp` wired and tested in `noko-server` (including canonical `muse_acp_grant_routes_through_catalog_factory` and `p7_sdk_grants`)
- [x] Unused `#[cfg(test)] Store::new` removed from `crates/services/noko-server/src/passkeys/storage.rs` so crate clippy exits `0`
- [x] All touched `.rs` files remain strictly `< 1000` lines with `#![forbid(unsafe_code)]`, zero `std::env` in library source (`src/`), and zero new `std::env` calls in tests (existing `#[ignore]` smoke test in `tests/p7_sdk_grants.rs` preserved untouched)
- [x] All seven verification commands pass with exit code `0`

## Progress Log
- Implemented adapter and server Muse wiring and added scoped route, grant, and canonical dispatch tests. Initial adapter verification passed 115 tests; initial server verification failed the new canonical dispatch test because `noko/muse-sdk-worker` is absent from the built-in catalog. See `tmp/muse-acp-and-unified-usage/muse-05-adapter-and-server/verification-server-lib.log`.
- The required catalog path `crates/services/noko-plugin/src/catalog/data.rs` is explicitly outside this plan's write scope and non-goals. Resolve the catalog/design ownership conflict before completing dispatch verification. Existing `std::env` calls in the assigned `p7_sdk_grants.rs` live smoke test also prevent the literal zero-`std::env` touched-file criterion.
- Final-source adapter tests passed 115/115 and grant tests passed 10/10; formatting passed. Server library tests failed with two existing dispatch timeouts and 14 tests not run. Clippy failed on `crates/services/noko-server/src/passkeys/storage.rs:165` (dead code), outside this plan's scope. Complete logs are in `tmp/muse-acp-and-unified-usage/muse-05-adapter-and-server/final-*.log`. Formal reviews remain pending.

- Redispatch amendment: registered the Muse catalog and parity entries and removed the unused test constructor. Current-source adapter 115/115, plugin 15/15, parity 1/1, and server library 16/16 passed; grant 10/10, clippy, and format gates also passed. Seven complete logs: `tmp/muse-acp-and-unified-usage/muse-05-adapter-and-server/redispatch-20261213-080803-gate-{1..7}.log`. Earlier scope blockers were resolved by the amendment.
