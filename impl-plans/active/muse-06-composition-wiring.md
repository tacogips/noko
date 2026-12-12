# Muse ACP Composition-Root Wiring and Mesh Quota Headroom Verification Plan

**Plan ID**: `muse-06-composition-wiring`
**Status**: Ready
**Design Reference**: `design-docs/specs/design-muse-acp-and-unified-usage.md` (§2.3, §3.5 item 5, §5.2, §5.3)
**Created**: 2026-12-13
**Last Updated**: 2026-12-13

## Related Plans
- **Depends On**: `impl-plans/active/muse-01-workflow-catalog-enums.md`, `impl-plans/active/muse-02-app-tui-enums.md`, `impl-plans/active/muse-04-unified-usage.md`, `impl-plans/active/muse-05-adapter-and-server.md`
- **Parallel Sibling (Wave 5)**: `impl-plans/active/muse-07-formal-policy-vectors.md`

## Intent and Context
Wire `MuseAcp` across the root `noko` crate's composition layer (`src/composition/*`) — environment parity overrides, provider mapping, catalog grants (`muse_grant`), execution host/sandbox read paths, ACP handoff registry (`AcpBackend::Muse => HarnessId::Muse`), and bot/drone backend selection — and verify `SubscriptionQuotaProbe` end-to-end mesh headroom behavior for Kiro zero-capacity (`Trial credits: 0/0` and `Credits (0 of 0 covered in plan), 0%`) and Muse (`muse usage --json`) in `tests/mesh_composition_wiring.rs` without pushing 976-line `src/composition/mesh.rs` over 1000 lines.

### Explicit Non-Goals
- Do NOT edit `src/composition/mesh.rs` (976 lines; already works unchanged with the new normalized `SubscriptionUsage` struct — place new mesh quota tests in `tests/mesh_composition_wiring.rs`).
- Do NOT modify `formal/`, `noko-formal-harness`, `Cargo.toml`, `Cargo.lock`, `.gitleaks.toml`, or `testdata/audit/signoff.toml`.

## Modules and Pinned Contracts

### 1. Composition Env, Providers, and Grants

#### `src/composition/env.rs`
**Status**: NOT_STARTED
Imitate `opencode`/`kiro` in `src/composition/env.rs:119-132`.
- Add `muse: launcher(env, "MUSE")?` (reading `NOKO_MUSE_ACP_CONFINED_LAUNCHER` and `NOKO_MUSE_ACP_WORKING_DIR`) to `ParityOverrideInputs`.

#### `src/composition/providers.rs`
**Status**: NOT_STARTED
Imitate `src/composition/providers.rs:35-46`.
- Add `Vendor::MuseAcp => Some(catalog::ExecutionBackend::MuseAcp)` in `vendor_backend` (and add a unit test assertion alongside `CursorAcp`).

#### `src/composition/grants.rs`
**Status**: NOT_STARTED
Imitate `kiro_grant` (`src/composition/grants.rs:311-344`) and `parity_worker_grant` (`src/composition/grants.rs:475-525`).
- Add `muse: Option<Cursor>` to `Providers` config struct.
- Add `pub fn muse_grant(root: &Path, workflow: WorkflowId) -> Option<SdkWorkerGrant>` validating absolute launcher/cwd, `safe_acp_launcher`, manifest models for `ExecutionBackend::MuseAcp`, and `default_model == "muse"`.
- In `parity_worker_grant`: map `SdkWorkerKind::Muse => ExecutionBackend::MuseAcp` and `SdkWorkerKind::Muse => SdkWorkerGrant::muse_acp(...)`.

### 2. Execution Host, Sandbox Build, ACP Registry, Bots, and Drones

#### `src/composition/execution/host.rs` and `src/composition/execution/build.rs`
**Status**: NOT_STARTED
Imitate `KiroAcp` / `OpenCodeAcp` in `src/composition/execution/host.rs:204-348,442-514` and `build.rs:202-211`.
- `host.rs`:
  - Include `Vendor::MuseAcp` in `ParityAgentExecutor` sandboxed vendor check, launcher-presence check (`self.overrides.muse()`), and working-dir selection.
  - Include `(AcpBackend::Muse, overrides.muse())` in `parity_agent_executor`, mapping `"muse"`, `Vendor::MuseAcp`, and `.with_muse_acp_launcher(driver)`.
  - Include `muse_grant(&ctx.app_root, id.clone())` and `(SdkWorkerKind::Muse, overrides.muse())` in `grants(...)`.
- `build.rs`: include `ctx.parity_overrides.muse()` in the sandbox `policy.read_paths` launcher loop (line 202) and `"noko/muse-sdk-worker"` in the built-in allowed plugin list (line 570, keeping `build.rs` at 971 lines `< 1000`).

#### `src/composition/execution/resolve.rs`, `src/composition/execution_factory.rs`, and `src/commands/workflow/db_helpers.rs` (Amendment Round 1)
**Status**: NOT_STARTED
Imitate `"noko/kiro-sdk-worker"`, `"noko/opencode-sdk-worker"`, and `"noko/pi-sdk-worker"` in `resolve.rs:763-765`, `execution_factory.rs:250-252`, and `db_helpers.rs:86-88`.
- Add `"noko/muse-sdk-worker"` (single-line addition per file) to each composition/workflow built-in plugin allowlist so workflows authored with `pluginId: "noko/muse-sdk-worker"` validate and dispatch consistently across inline, DB-seeded, and CLI execution paths. Keep `resolve.rs` at 971 lines (`< 1000`).

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 1)
Aligned with Wave 5 `muse-05-adapter-and-server` amendment registering `"noko/muse-sdk-worker"` in `noko-plugin::catalog::BUILTIN_WORKFLOW_IDS`:
- Added exact paths `src/composition/execution/resolve.rs`, `src/composition/execution_factory.rs`, and `src/commands/workflow/db_helpers.rs` to `muse-06-composition-wiring` `writePaths` (and noted the single-line `"noko/muse-sdk-worker"` allowlist addition in already-owned `src/composition/execution/build.rs`), keeping `muse-06` 100% disjoint from `muse-05` and sibling `muse-07`.

#### `src/composition/serve/acp_registry.rs`
**Status**: NOT_STARTED
Imitate `src/composition/serve/acp_registry.rs:340-346`.
- Map `AcpBackend::Muse => HarnessId::Muse`.

#### `src/composition/bots.rs`, `src/composition/drones/worker.rs`, and `src/composition/drones/readonly.rs`
**Status**: NOT_STARTED
Imitate `kiro-acp`/`opencode-acp` mappings in `bots.rs:284`, `drones/worker.rs:40-41`, and `drones/readonly.rs:50-51`.
- Map `"muse-acp" => Backend::MuseAcpAgent`.

### 3. Mesh Quota Headroom Integration Test

#### `tests/mesh_composition_wiring.rs`
**Status**: NOT_STARTED
- Add deterministic tests exercising `noko::composition::mesh::SubscriptionQuotaProbe` (with mock `kiro-cli` and mock `muse` scripts on temp `PATH`, zero live network/credentials):
  - Mock `kiro-cli` returning `Trial credits: 0/0` -> `AiQuotaHeadroom { vendor: "kiro-acp", remaining_ratio: 0.0, rate_limited: true, .. }`.
  - Mock `kiro-cli` returning `Credits (0 of 0 covered in plan), 0%` -> `AiQuotaHeadroom { vendor: "kiro-acp", remaining_ratio: 0.0, rate_limited: true, .. }`.
  - Mock `muse` returning `muse usage --json` allowance (e.g. 40% 5h, 75% weekly) -> `AiQuotaHeadroom { vendor: "muse-acp", remaining_ratio: 0.25, rate_limited: false, .. }`.

## Key Pitfalls and What Not To Do
- **DO NOT touch `src/composition/mesh.rs`**: It is 976 lines; keep new tests in `tests/mesh_composition_wiring.rs`.
- **No `std::env` in `src/composition/`**: Remember `noko-archtest` enforces `EnvIsolation` on `src/**` (except `src/main.rs`). Read `NOKO_MUSE_ACP_*` exclusively from the passed `&noko_sandbox::EnvMap` in `src/composition/env.rs`.
- **Line limits**: Keep all touched `.rs` files strictly `< 1000` lines (`build.rs` is 969 lines and `resolve.rs` is 970 lines — add only the exact single-line `Muse` entries so both remain <= 971 lines).

## Test Matrix
- `src/composition/env.rs` unit test: `NOKO_MUSE_ACP_CONFINED_LAUNCHER` + `NOKO_MUSE_ACP_WORKING_DIR` rejected without `NOKO_PARITY_MODE=1`, accepted with `NOKO_PARITY_MODE=1` and absolute paths, rejected when only one is set.
- `src/composition/providers.rs` unit test: `vendor_backend(Vendor::MuseAcp) == Some(ExecutionBackend::MuseAcp)`.
- `src/composition/serve/acp_registry.rs` unit test: `ExecutorRegistrar::register(..., AcpBackend::Muse, ...)` binds `HarnessId::Muse` and cleans up on drop.
- `tests/mesh_composition_wiring.rs`: Kiro implicit `0/0` and explicit `0%` zero-capacity fixtures both produce `remaining_ratio == 0.0` and `rate_limited == true`; Muse fixture produces exact measured headroom.

## Module Status

| Module | File Path | Status | Tests |
|---|---|---|---|
| Composition env | `src/composition/env.rs` | NOT_STARTED | unit |
| Composition providers | `src/composition/providers.rs` | NOT_STARTED | unit |
| Composition grants | `src/composition/grants.rs` | NOT_STARTED | unit |
| Execution host, build & resolve | `src/composition/execution/{host,build,resolve}.rs` | NOT_STARTED | unit |
| Execution factory & workflow DB helpers | `src/composition/execution_factory.rs`, `src/commands/workflow/db_helpers.rs` | NOT_STARTED | unit |
| ACP registry | `src/composition/serve/acp_registry.rs` | NOT_STARTED | unit |
| Bots & drones | `src/composition/{bots,drones/worker,drones/readonly}.rs` | NOT_STARTED | unit |
| Mesh quota wiring test | `tests/mesh_composition_wiring.rs` | NOT_STARTED | integration |

## Verification Commands
```bash
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-06-composition-wiring" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-06-composition-wiring/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko --lib -E 'test(composition)'
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-06-composition-wiring" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-06-composition-wiring/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko --test mesh_composition_wiring
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-06-composition-wiring" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-06-composition-wiring/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-archtest
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" CARGO_TARGET_DIR="$PWD/target/muse-build/muse-06-composition-wiring" CARGO_BUILD_BUILD_DIR="$PWD/target/muse-build/muse-06-composition-wiring/build" mise exec -- cargo clippy -p noko --lib --test mesh_composition_wiring -- -D warnings
CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko -- --check
```
Expected evidence: all five commands exit `0`, composition unit tests, `mesh_composition_wiring`, and `noko-archtest` pass with zero clippy warnings and zero fmt diffs.

## Completion Criteria
- [ ] `src/composition/{env,providers,grants,execution/host,execution/build,execution/resolve,execution_factory,serve/acp_registry,bots,drones/worker,drones/readonly}.rs` and `src/commands/workflow/db_helpers.rs` wired for `MuseAcp` and `"noko/muse-sdk-worker"`
- [ ] `tests/mesh_composition_wiring.rs` verifies Kiro zero-capacity (both `0/0` and explicit `0%`) yields `remaining_ratio == 0.0` / `rate_limited == true` and Muse usage yields measured headroom
- [ ] `src/composition/mesh.rs` untouched; every touched `.rs` file strictly `< 1000` lines
- [ ] `noko-archtest`, clippy, fmt, and scoped nextest all pass with exit code `0`

## Progress Log
- Pending implementation.
