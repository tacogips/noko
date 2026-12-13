# Integration Test Binary Consolidation (`0.1.0`)

Design specification for consolidating 351 of 355 standalone top-level integration test files (`tests/*.rs`) across the 8 heaviest workspace crates in `noko` (`0.1.0`) into one `tests/integration/main.rs` binary per crate, relaxing one debug-mode post-assertion wall-clock check in `noko-publicweb`, and synchronizing `testdata/audit/traceability/*.toml` in a final dependency wave.

## Overview

Cargo compiles every top-level `tests/*.rs` file as an independent test binary. Across the 8 heaviest crates in `noko` (`0.1.0`), 355 standalone `tests/*.rs` files produce 355 separate linked executables, inflating link time, target disk footprint, and macOS XProtect per-binary launch overhead.

Consolidating top-level integration test files into a single `tests/integration/main.rs` per crate replaces 351 standalone binaries with 8 binaries while preserving:

- Per-test process isolation under `cargo nextest` (nextest executes every `#[test]` in its own process regardless of binary count).
- Module-level namespace isolation (each moved file `<stem>.rs` becomes `mod <stem>;` inside `tests/integration/main.rs`).
- All explicit cutover gate binaries referenced by `testdata/audit/matrix.toml`, `mise-tasks/p10/cutover`, and `mise-tasks/p10/perf`.
- All `src/`-to-`tests/` `#[path = "..."]` and `CARGO_MANIFEST_DIR` fixture references across the workspace without modifying production source files outside the single `noko-publicweb` test line.
- 100% traceability integrity verified by `noko-audit`.

## Scope and Target Inventory

### 1. Eight Target Crates (351 of 355 Top-Level `tests/*.rs` Files)

| Crate | Test Directory | Top-Level `.rs` | Consolidated into `tests/integration/main.rs` | Retained Standalone `.rs` | Pre-Existing Multi-File `tests/<dir>/main.rs` (Unchanged) |
| --- | --- | ---: | ---: | ---: | --- |
| `noko` | `tests/` | 115 | 111 | 4 | none |
| `noko-registry` | `crates/core/noko-registry/tests/` | 47 | 47 | 0 | none |
| `noko-runner` | `crates/core/noko-runner/tests/` | 30 | 30 | 0 | `riela_loop` |
| `noko-pkg` | `crates/core/noko-pkg/tests/` | 31 | 31 | 0 | none |
| `noko-ai-agents` | `crates/ai-agents/noko-ai-agents/tests/` | 35 | 35 | 0 | `agent_inproc`, `cli_and_usage`, `codex_driver` |
| `noko-adapter` | `crates/services/noko-adapter/tests/` | 37 | 37 | 0 | none |
| `noko-server` | `crates/services/noko-server/tests/` | 27 | 27 | 0 | none |
| `noko-graphql` | `crates/services/noko-graphql/tests/` | 33 | 33 | 0 | none |
| **Total** | | **355** | **351** | **4** | **4** |

### 2. Retained Standalone Binaries

1. **Four Root Cutover Gate Binaries (`tests/`)**:
   - `tests/contract_surface.rs` (with `tests/contract_surface/` submodules)
   - `tests/cli_excluded_legacy.rs`
   - `tests/examples_conformance.rs`
   - `tests/perf_budgets.rs`

   These 4 files MUST remain at top-level `tests/<name>.rs` because `testdata/audit/matrix.toml`, `mise-tasks/p10/cutover`, and `mise-tasks/p10/perf` invoke them explicitly via `--test <name>` or `binary(perf_budgets)`.

2. **Four Pre-Existing Multi-File `tests/<dir>/main.rs` Binaries**:
   - `crates/core/noko-runner/tests/riela_loop/main.rs`
   - `crates/ai-agents/noko-ai-agents/tests/agent_inproc/main.rs`
   - `crates/ai-agents/noko-ai-agents/tests/cli_and_usage/main.rs`
   - `crates/ai-agents/noko-ai-agents/tests/codex_driver/main.rs`

   These 4 directories are already consolidated multi-file binaries (5 to 13 submodules each). Leaving them untouched keeps consolidation strictly aligned to the 351 top-level `tests/*.rs` target set and avoids unnecessary rewrites of their internal `crate::` paths and self-spawning `codex_driver` worker tests.

### 3. `noko-publicweb` Debug-Mode Deadline Widening

- **File**: `crates/services/noko-publicweb/src/parser/page.rs` (line 385, inside `tests::overlapping_regions_charge_one_shared_work_budget`).
- **Change**: Widen `let deadline = Instant::now() + Duration::from_secs(5);` to `Duration::from_secs(15)`.
- **Rationale**: `design-docs/specs/design-verification-cutover.md` (Section 5.2.5) already records `noko-publicweb` page budget as a debug-mode CPU contention flake. The test verifies `Err(ParseError::TooLarge)` before checking `Instant::now() < deadline`; widening the post-check wall-clock slack from 5s to 15s prevents spurious debug-mode failures under load without relaxing the work-budget invariant.
- **Scheduling**: Include in one non-overlapping Wave 1 implementation plan (distinct from all 8 consolidation crates' `tests/` directories) and verify via targeted `noko-publicweb` test execution.

### 4. Protected Files and Non-Goals

- **Protected files (NEVER modify)**: `.gitleaks.toml`, `testdata/audit/signoff.toml`, `testdata/audit/matrix.toml`, `Cargo.toml` (root or crate manifests), and `Cargo.lock`. All 8 target crates use Cargo default `autotests`, which automatically discovers `tests/integration/main.rs` as binary `integration` with zero manifest changes.
- **Out of scope**: Crates outside the 8 target crates and `noko-publicweb`; `testdata/audit/live-evidence.toml` (all cases are owner-waived under `D37` and not validated against `nextest list` by `noko-audit`).
- **Approved scope decision (`scripts/lima/linux-verify.sh`)**: Moving `tests/cli_bundle_container_command.rs` into `tests/integration/main.rs` prefixes its five ignored `real_engine_runs_*` tests (`tests/cli_bundle_container_command.rs:493-519`) with `cli_bundle_container_command::`. That prefix would otherwise change `scripts/lima/linux-verify.sh:24`'s `test(/container/)` privileged selector from 0 matches before consolidation to 5 matches after consolidation while `scripts/lima/linux-verify.sh:27` omits `NOKO_E2E_CONTAINER_RUNTIME` and `NOKO_E2E_CONTAINER_IMAGE`. Per approved Option A in [pending-integration-test-lima-selection.md](../user-qa/pending-integration-test-lima-selection.md), `inttests-01-noko` narrows `scripts/lima/linux-verify.sh:24` with `test(/^cli_bundle_container_command::real_engine_runs_/)` excluded so pre-consolidation privileged selection is preserved verbatim.

## Rust Module Wiring and Structural Invariants

Every consolidated crate MUST satisfy the following boundaries:

1. **File Length Policy**: Every touched `.rs` file MUST remain strictly under 1,000 lines (`< 1,000`). Near-limit files (`acp_external.rs` at 997 lines, `handover_disk.rs` at 980 lines, `compact_configured.rs` at 972 lines, `cli_workflow_paths.rs` at 958 lines, `publish_contract.rs` at 958 lines, `passkeys.rs` at 957 lines, `registry_index.rs` at 950 lines, `execution_launch_overrides.rs` at 947 lines, `consolidation_delete.rs` at 946 lines, `consolidation_runtime.rs` at 945 lines, `production_principals.rs` at 945 lines, `catalog_claimed_launch.rs` at 940 lines, `execution_overrides.rs` at 939 lines) must not grow to 1,000+ lines; if any touched file would reach 1,000 lines, split it per `.claude/skills/rust-coding-standards/SKILL.md`.
2. **Crate-Root Safety Attribute**: Place `#![forbid(unsafe_code)]` at the top of each `tests/integration/main.rs` crate root. Remove duplicate `#![forbid(unsafe_code)]` from moved child files to avoid redundant inner-attribute noise under `-D warnings`.
3. **Conditional Compilation (`#![cfg(...)]`) Hoisting**: Move every file-level `#![cfg(...)]` inner attribute (`#![cfg(unix)]`, `#![cfg(target_os = "macos")]`, `#![cfg(target_os = "linux")]`, `#![cfg(any(target_os = "linux", target_os = "macos"))]`, `#![cfg(all(target_os = "macos", target_arch = "aarch64"))]`) out of the moved child file onto its `mod <stem>;` declaration in `tests/integration/main.rs`. This ensures non-matching platforms skip loading the child module cleanly.
4. **Lint Inner Attributes (`#![allow(...)]`)**: Keep module-scoped `#![allow(dead_code)]` / `#![allow(unused_imports)]` as valid inner attributes or convert to outer `#[allow(...)]` on `mod <stem>;` in `main.rs` so `cargo clippy -p <crate> --tests -- -D warnings` passes with zero warnings.
5. **Helper Directories vs. Companion Submodule Directories**:
   - **Retain at `tests/<dir>/`** any helper or fixture directory referenced by standalone root tests, `src/` `#[path = "..."]` / `concat!(env!("CARGO_MANIFEST_DIR"), "/tests/...")` inclusions (intra-crate or cross-crate), or `CARGO_MANIFEST_DIR`-relative fixture lookups. Declare shared Rust helper modules once in `tests/integration/main.rs` using `#[path = "../<dir>/..."] mod <helper>;`, and import them in moved child modules via `use crate::<helper>;` (never re-declare `mod <helper>;` in child files).
   - **Move into `tests/integration/<stem>/`** any companion submodule directory belonging exclusively to a single moved test `<stem>.rs`. Inside `tests/integration/<stem>.rs`, `#[path = "<stem>/<submod>.rs"] mod <submod>;` remains valid (Rust resolves `#[path]` relative to the containing file's directory `tests/integration/`), or simplifies to `mod <submod>;` (which resolves to `tests/integration/<stem>/<submod>.rs`).
6. **Relative Path Depth Adjustments (`include_str!`, `include_bytes!`, `#[path]`)**:
   - Moving a file from `tests/<name>.rs` to `tests/integration/<name>.rs` increases its directory depth by one level.
   - Every relative path in `include_str!(...)`, `include_bytes!(...)`, or `#[path = "..."]` pointing outside `tests/integration/` MUST add one leading `../`.
   - `env!("CARGO_MANIFEST_DIR")` paths do NOT change because the crate manifest directory is unchanged.
7. **Crate-Root Item References (`crate::`)**:
   - References to shared helpers declared in `tests/integration/main.rs` (such as `crate::common::...` and `crate::catalog_fixture::...`) remain valid at the new crate root.
   - Any `crate::<local_fn>()` that previously referred to a function defined inside the same standalone test file MUST change to `self::<local_fn>()` (or `super::<local_fn>()` from an inline submodule).
8. **Shared Test-File Deduplication**:
   - When multiple standalone files previously included another test file via `#[path = "<other>.rs"] mod <alias>;`, compiling it both as `mod <other>;` in `main.rs` and via `#[path]` would duplicate its tests. Instead, mark its shared helpers `pub(crate)` in `tests/integration/<other>.rs` and import them via `use crate::<other> as <alias>;` in consuming sibling modules.
9. **Self-Spawning `std::env::current_exe()` Child Tests**:
   - Integration tests that spawn `std::env::current_exe()` with `--exact <test_path>` MUST prefix `<test_path>` with `<module>::` to match the new full test path inside the `integration` binary.
   - Where a self-spawning test does not already assert `"1 passed"` on child stdout (specifically `tests/cli_stores_composition.rs`), assert `"1 passed"` or verify the child ran the exact prefixed test name so a mismatched `--exact` filter cannot silently exit 0 with `0 passed`.

Illustrative `tests/integration/main.rs` root pattern:

```rust
#![forbid(unsafe_code)]

#[path = "../common/mod.rs"]
mod common;

#[cfg(unix)]
mod cli_auth;
#[cfg(target_os = "linux")]
mod cli_media_attachment;
```

## Per-Crate Consolidation Contracts

### 1. Root `noko` (`tests/`)

- **Move (111 files)**: All top-level `tests/*.rs` except `contract_surface.rs`, `cli_excluded_legacy.rs`, `examples_conformance.rs`, `perf_budgets.rs` into `tests/integration/<stem>.rs`, declared in `tests/integration/main.rs`.
- **Move companion directories**: `tests/cli_workflow_paths/` and `tests/run_apple_container/` into `tests/integration/`. Keep `tests/contract_surface/` at `tests/contract_surface/` (owned by standalone `tests/contract_surface.rs`).
- **Retain helper and fixture directories at `tests/`**:
  - `tests/common/` (reused by standalone `tests/examples_conformance.rs` via `mod common;` and by `tests/integration/main.rs` via `#[path = "../common/mod.rs"] mod common;`; child modules replace `mod common;` with `use crate::common;` and replace `#[path = "common/config_db.rs"] mod config_db;` with `use crate::common::config_db;`).
  - `tests/support/` (`src/commands/tui.rs`, `src/commands/tui/busy_turn_test.rs`, `src/composition/serve/standalone.rs`, `src/composition/events.rs` include `/tests/support/short_socket.rs` via `CARGO_MANIFEST_DIR`; declare `#[path = "../support/short_socket.rs"] mod short_socket;` in `tests/integration/main.rs`).
  - `tests/support_git/` (`src/composition/execution/tests/git_grant.rs:14` includes `../../../../tests/support_git/mod.rs`; declare `#[path = "../support_git/mod.rs"] mod support_git;` in `tests/integration/main.rs`).
  - `tests/fixtures/` (referenced via `CARGO_MANIFEST_DIR` by `src/` and `tests/`; in `tests/integration/drone_launcher.rs`, update `#[path = "fixtures/drones/{live,seatbelt,boundary}.rs"]` to `../fixtures/drones/...`; `tests/fixtures/drones/live.rs` stays in place so its `include_str!("live_acp.py")` stays valid).
  - `tests/bundle_command_support/`, `tests/cli_gc_support/`, `tests/work_task_support/`: retain at `tests/` (note `bundle_command_support/mod.rs` uses `#[path = "../support/isolated_home.rs"]`, and `work_task_support/mod.rs` uses `use crate::common::config_db::IsolatedNokoEnv;`, both of which remain valid when declared once in `tests/integration/main.rs` via `#[path = "../<dir>/mod.rs"] mod <dir>;`).
- **Relative path adjustments**:
  - `tests/integration/autonomy_outbox_constructor.rs`: `#[path = "../../src/composition/serve/autonomy_outbox.rs"]`
  - `tests/integration/serve_autonomy_e2e.rs`: `#[path = "../../src/composition/serve/autonomy_synthetic.rs"]`
  - `tests/integration/chat_end_to_end.rs`: `include_str!("../fixtures/chat/...")` (3 calls)
  - `tests/integration/cli_exec_overrides.rs`: `include_str!("../fixtures/plugin-action/noko-plugin.toml")`
  - `tests/integration/cli_instance.rs`: `include_str!("../fixtures/plugin-action/noko-plugin.toml")`
- **Platform `#[cfg(...)]` hoisting in `tests/integration/main.rs`**: 17 `#[cfg(unix)]` modules plus `cli_bundle_container_command` (`any(target_os = "linux", target_os = "macos")`), `cli_media_attachment` (`target_os = "linux"`), `cli_plugin_trust` (`target_os = "macos"`), `run_greeting_container` (`target_os = "macos"`), and `serve_autonomy_e2e` (`any(target_os = "macos", target_os = "linux")`).
- **Self-spawning `current_exe()` update**:
  - `tests/integration/cli_stores_composition.rs`: prefix `--exact` child test names with `cli_stores_composition::` and assert child stdout confirms `"1 passed"`.
- **Lima privileged-selector scope gate (Resolved — Option A Approved)**:
  - Option A of [pending-integration-test-lima-selection.md](../user-qa/pending-integration-test-lima-selection.md) is approved for `inttests-01-noko` (`scripts/lima/linux-verify.sh` authorized).
  - Under the approved narrow amendment (excluding `test(/^cli_bundle_container_command::real_engine_runs_/)` from `scripts/lima/linux-verify.sh:24` without altering the five tests, their `NOKO_E2E_CONTAINER_*` prerequisites, adjacent privileged selections, or skip/count checks), verify syntax (`bash -n scripts/lima/linux-verify.sh`), direct selection of all five tests (`mise exec -- cargo nextest list -p noko --test integration --run-ignored only -E 'test(/^cli_bundle_container_command::real_engine_runs_/)'`), and zero overlap with the Lima privileged filter (`lima_filter=$(sed -n "s/^filter='\(.*\)'$/\1/p" scripts/lima/linux-verify.sh) && test -n "$lima_filter" && mise exec -- cargo nextest list -p noko --test integration --run-ignored only -E "($lima_filter) & test(/^cli_bundle_container_command::real_engine_runs_/)"`).

### 2. `noko-registry` (`crates/core/noko-registry/tests/`)

- **Move (47 files)**: All 47 top-level `tests/*.rs` into `tests/integration/<stem>.rs`.
- **Move companion directories**: `consolidation_delete/` and `definition_lifecycle/` into `tests/integration/`.
- **Relative path adjustment**: `tests/integration/mutable_registration.rs`: `include_bytes!("../../../../../testdata/golden/interop/c-registry/prepared/interrupted/.registry-state/transactions/capture-registry.json")`.
- **Platform `#[cfg(...)]` hoisting**: 18 `#[cfg(unix)]` modules in `tests/integration/main.rs`.

### 3. `noko-runner` (`crates/core/noko-runner/tests/`)

- **Move (30 files)**: All 30 top-level `tests/*.rs` into `tests/integration/<stem>.rs`.
- **Retain pre-existing binary**: Leave `tests/riela_loop/` (`main.rs` + 4 submodules) untouched.
- **Move companion directory**: `fanout_change_tracking/` into `tests/integration/`.
- **Retain cross-crate helper**: Leave `tests/fanout_external/support.rs` at `tests/fanout_external/support.rs` because `crates/services/noko-server/src/workflow_ops/nested_tests.rs:9` includes it via `CARGO_MANIFEST_DIR`. Declare `#[path = "../fanout_external/support.rs"] pub(crate) mod fanout_external_support;` (or `mod support;`) in `tests/integration/main.rs` and import it in `fanout_external.rs` and `fanout_external_nested.rs`.
- **Shared test-file deduplication**: In `tests/integration/local_fanout_execution.rs`, mark `reopen_scenario` `pub(crate)`; in `tests/integration/fanout_policies.rs`, replace `#[cfg(unix)] #[path = "local_fanout_execution.rs"] mod reopen_harness;` with `#[cfg(unix)] use crate::local_fanout_execution as reopen_harness;`.
- **Platform `#[cfg(...)]` hoisting**: 21 `#[cfg(unix)]` modules in `tests/integration/main.rs`.

### 4. `noko-pkg` (`crates/core/noko-pkg/tests/`)

- **Move (31 files)**: All 31 top-level `tests/*.rs` into `tests/integration/<stem>.rs`.
- **Relative path adjustments**:
  - `tests/integration/github_contract.rs`: `#[path = "../../src/github.rs"] mod github;`
  - `tests/integration/plugin_manifest_events.rs`: `include_str!("../../../../plugins/webhooky/noko-plugin.toml")`
- **Platform `#[cfg(...)]` hoisting**: 22 `#[cfg(unix)]` modules in `tests/integration/main.rs`.

### 5. `noko-ai-agents` (`crates/ai-agents/noko-ai-agents/tests/`)

- **Move (35 files)**: All 35 top-level `tests/*.rs` into `tests/integration/<stem>.rs`.
- **Retain pre-existing binaries & assets**: Leave `agent_inproc/`, `cli_and_usage/`, `codex_driver/`, `live-launchers/` (referenced by `opencode_live.rs` and `pi_live.rs` via `crates/ai-agents/noko-ai-agents/tests/live-launchers/...`), and the `*-live-smoke.sh` scripts at `tests/`.
- **Move companion directories**: `acp_external/` and `pi_rpc/` into `tests/integration/`.
- **Near-limit file check**: `acp_external.rs` is 997 lines; hoisting `#![cfg(unix)]` to `main.rs` and simplifying its 4 `#[path = "acp_external/..."]` lines reduces it below 995 lines (strictly `< 1,000`).
- **Auxiliary smoke script update and proposed `README.md` live-smoke amendment**:
  - Update `crates/ai-agents/noko-ai-agents/tests/pi-live-smoke.sh:103` from `--test pi_live` to `--test integration -E 'test(/^pi_live::/)'` so the crate's own live smoke script targets the consolidated binary. (The other three `*-live-smoke.sh` scripts already use `-E 'test(/.../)'` filters.)
  - **Proposed narrow amendment (`README.md:322-340`, kept outside active worker `writePaths` until explicit owner authorization)**: `README.md:322-340` publishes five `noko-ai-agents` live-smoke model-listing commands (`openrouter`, `openai`, `anthropic`, `gemini`, `cursor`) using `--test models_<provider>` and `--ignored --exact live_<provider>_model_listing`. Because `README.md` is not authorized in the effective workflow input, `README.md` MUST remain outside active worker write scope until explicit owner authorization is granted for `inttests-05-noko-ai-agents` to edit lines 322-340 only. Retain the proposed target and selector replacements (`--test integration` and `--ignored --exact models_<provider>::live_<provider>_model_listing`, preserving each provider's `NOKO_TEST_LIVE_<PROVIDER>=1` opt-in, `--locked`, and `#[ignore]` attribute) and verify all five targets offline in `inttests-05-noko-ai-agents` via `for provider in openrouter openai anthropic gemini cursor; do mise exec -- cargo test --locked --offline -p noko-ai-agents --test integration -- --ignored --exact "models_${provider}::live_${provider}_model_listing" --list || exit; done`.
- **Platform `#[cfg(...)]` hoisting**: 6 `#[cfg(unix)]` modules in `tests/integration/main.rs`.

### 6. `noko-adapter` (`crates/services/noko-adapter/tests/`)

- **Move (37 files)**: All 37 top-level `tests/*.rs` into `tests/integration/<stem>.rs`.
- **Move companion directories**: `builtin_memory/`, `builtin_write_intent/`, `d22_engine_acceptance/`, `workflow_plugin/` into `tests/integration/`.
- **Relative path adjustment**: `tests/integration/native_apple_container.rs`: `include_bytes!("../../../noko-sandbox/tests/fixtures/apple/image-inspect.json")`.
- **Platform `#[cfg(...)]` hoisting**: 9 `#[cfg(unix)]` modules plus `d22_engine_acceptance` (`target_os = "linux"`), `instagram_authored`, `native_fail_stop`, `web_authored_launch`, `workflow_plugin` (`target_os = "macos"`), and `x_reader_launch_smoke` (`all(target_os = "macos", target_arch = "aarch64")`).
- **Self-spawning `current_exe()` updates**:
  - `tests/integration/native_lifecycle.rs:106`: `"native_suspended_crash_fixture"` -> `"native_lifecycle::native_suspended_crash_fixture"`
  - `tests/integration/native_fail_stop.rs:180`: `"fail_stop_drop_child"` -> `"native_fail_stop::fail_stop_drop_child"`

### 7. `noko-server` (`crates/services/noko-server/tests/`)

- **Move (27 files)**: All 27 top-level `tests/*.rs` into `tests/integration/<stem>.rs`.
- **Move companion directories**: `builtin_host/`, `catalog_builtin_data/`, `catalog_builtin_state/`, `phase6_domains_http/`, `production_principals/` into `tests/integration/`.
- **Retain `src/`-included directories at `tests/`**:
  - `tests/media_durability/recovery.rs` MUST remain at `tests/media_durability/recovery.rs` because `crates/services/noko-server/src/builtin_execution/media/custody/recovery.rs:276` includes it via `#[path = "../../../../tests/media_durability/recovery.rs"]` (and `media_durability.rs` does not declare `mod recovery;`).
  - `tests/support/` and `tests/fixtures/` MUST remain at `tests/` because `crates/services/noko-server/src/builtin_execution/media/tools.rs:411` includes `../../../tests/support/container_media_tools.rs`, which in turn reads `../fixtures/media/{synthetic-av.mkv,SHA256SUMS}`.
  - Declare `#[path = "../support/catalog_fixture.rs"] pub(crate) mod catalog_fixture;` once in `tests/integration/main.rs`; the 5 direct catalog test files (`catalog_builtin_cache.rs`, `catalog_builtin_data.rs`, `catalog_builtin_fixture_smoke.rs`, `catalog_builtin_signals.rs`, `catalog_builtin_state.rs`) replace `#[path = "support/catalog_fixture.rs"] mod catalog_fixture;` with `use crate::catalog_fixture;`, `p11_openrouter_decisions_workflow.rs` and `p7_typesafe_workflow.rs` replace their inline `mod support { pub mod catalog_fixture; }` and `use support::catalog_fixture::CatalogFixture;` with `use crate::catalog_fixture::CatalogFixture;`, and `catalog_builtin_state/state.rs`'s existing `use crate::catalog_fixture::CatalogFixture;` resolves unchanged.
- **Relative path adjustments**:
  - `tests/integration/catalog_claimed_launch.rs`: `include_str!("../../../../../tests/fixtures/run/simple/workflow.json")`
  - `tests/integration/passkeys.rs`: `include_bytes!("../fixtures/webauthn-rs256-test-only.pkcs1.der")`
- **Platform `#[cfg(...)]` hoisting**: 19 `#[cfg(unix)]` modules in `tests/integration/main.rs`.
- **Self-spawning `current_exe()` updates**:
  - `tests/integration/media_durability.rs:75`: `"media_binding_store_child_verifies_winner"` -> `"media_durability::media_binding_store_child_verifies_winner"`
  - `tests/integration/phase6_domains_http/inline_builtin/cancellation_test.rs:153`: `"inline_builtin::cancellation_test::unverified_native_stop_retains_custody_in_isolated_process"` -> `"phase6_domains_http::inline_builtin::cancellation_test::unverified_native_stop_retains_custody_in_isolated_process"`

### 8. `noko-graphql` (`crates/services/noko-graphql/tests/`)

- **Move (33 files)**: All 33 top-level `tests/*.rs` into `tests/integration/<stem>.rs`.
- **Move companion directories**: `builtin_factory/`, `execution_launch/` (except `resume_fixture_support.rs`), `execution_rerun/`, `handover_owner_loss/`, `handover_runtime_cancellation/`, `host_plugin_provider/`, `native_execution/` into `tests/integration/`.
- **Retain `src/`-included files at `tests/` and wire `resume_fixture_support` cleanly**:
  - `tests/execution_recovery/` MUST remain at `tests/execution_recovery/` (`crates/services/noko-graphql/src/execution/recovery.rs:7` includes `../../tests/execution_recovery/fanout.rs`).
  - `tests/execution_launch/resume_fixture_support.rs` MUST remain at `tests/execution_launch/resume_fixture_support.rs` because root `src/composition/serve/monitor_resume_tests.rs:37` includes `../../../crates/services/noko-graphql/tests/execution_launch/resume_fixture_support.rs`, supplies its own `mod uuid` at line 26 (consumed by `uuid::Uuid::new_v4()` at `resume_fixture_support.rs:234`), and supplies its own `struct Projector` at line 40. The ONLY permitted downstream edit to `crates/services/noko-graphql/tests/execution_launch/resume_fixture_support.rs` is a visibility-only change (`pub(super)` -> `pub(crate)`) on its five declarations (`Driver` at line 17, `FixtureFactory` at line 107, `provider` at line 150, `suspend` at line 216, and `suspend_as` at line 226), leaving its path, `use super::*;`, `Projector`, `uuid::Uuid::new_v4()`, logic, and assertions otherwise untouched.
  - **Fixture dependency contract**: `resume_fixture_support.rs` opens with `use super::*;`, constructs `Arc::new(Projector)` (line 145), and invokes `uuid::Uuid::new_v4()` (line 234). Because Rust forbids a `pub(crate) use` re-export from widening `pub(super)` declarations (`E0364`/`E0603`), widening those five declarations to `pub(crate)` allows the private `mod inner;` inside the GraphQL host module to legally re-export them to sibling GraphQL test modules while remaining strictly compatible with `src/composition/serve/monitor_resume_tests.rs` (where `pub(crate)` is a strict superset of `pub(super)`).
  - **GraphQL fixture host module (`tests/integration/resume_fixture_support.rs`)**: Declare a single out-of-line module `#[cfg(unix)] mod resume_fixture_support;` in `crates/services/noko-graphql/tests/integration/main.rs`. Inside `crates/services/noko-graphql/tests/integration/resume_fixture_support.rs`:
    - Import every parent symbol expected by `use super::*;`: `std::sync::{Arc, Mutex}`, `tokio::sync::oneshot`, `noko_clock::Clock`, `noko_graphql::execution::{ExecutionFactory, ExecutionRejection, SqliteExecutionProvider, TrustedWorkflow}`, `noko_runner::{dispatch::driver::{DispatchDriver, DispatchNode}, runner::{dispatch::MonitoredOutput, execution::StagedStepOutput}}`, `noko_session::{Attachment, AttachmentProjector, ProjectedAttachment, ProjectionError, SessionId, SessionSnapshot, SessionStatus, StepExecution}`, `noko_store_sqlite::SqliteStore`, `noko_workflow::{model::{NodeId, StepId, WorkflowDefinition}, validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidatedWorkflow}}`, and `serde_json::{Value, json}`. (`uuid::Uuid::new_v4()` resolves directly to `uuid.workspace = true` from `crates/services/noko-graphql/Cargo.toml:24`.)
    - Define the local unit `struct Projector;` implementing `AttachmentProjector` (`unreachable!()`).
    - Include the retained file once as an out-of-line submodule (`#[path = "../execution_launch/resume_fixture_support.rs"] mod inner;`, which resolves relative to `tests/integration/` directly to `tests/execution_launch/resume_fixture_support.rs`) and re-export its five `pub(crate)` items via `pub(crate) use inner::{Driver, FixtureFactory, provider, suspend, suspend_as};`.
    - In `execution_launch.rs`, `execution_continuation.rs`, and `execution_launch_controls.rs`, replace `#[path = "execution_launch/resume_fixture_support.rs"] mod resume_fixture_support;` with `use crate::resume_fixture_support;`. Existing submodules under `execution_launch/` (`resume_fixtures.rs`, `serve_resume.rs`, `git_resume.rs`) continue resolving `super::resume_fixture_support` through `execution_launch`'s re-binding without changing GraphQL test IDs or assertions.
  - **Crate-scoped regression checks**:
    - Assigned to the `noko-graphql` plan (verifies only `-p noko-graphql`):
      - `mise exec -- cargo clippy -p noko-graphql --tests -- -D warnings`
      - `mise exec -- cargo nextest run -p noko-graphql --test integration -E 'test(/^execution_launch::|^execution_continuation::|^execution_launch_controls::/)'`
    - Assigned to the root `noko` plan (verifies only `-p noko`, confirming `src/composition/serve/monitor_resume_tests.rs` continues compiling and passing with the `pub(crate)` visibility change):
      - `mise exec -- cargo nextest run -p noko --lib -E 'test(admitted_system_resume_notifies_monitor_and_remote_resume_is_denied) | test(local_serve_rerun_creates_admitted_successor)'`
- **Shared test-file deduplication**: In `tests/integration/handover_disk.rs` (980 lines), mark shared helpers (`test_root`, `fixture`, `mount_runtime_authority`, `actor`, `now`, and any other helpers called by consumers) `pub(crate)`; in `handover_owner_loss.rs`, `handover_takeover_options.rs`, and `handover_runtime_cancellation.rs`, replace `#[path = "handover_disk.rs"] mod fixture;` with `use crate::handover_disk as fixture;`.
- **Crate-root path fix**: In `tests/integration/work_handover_composed.rs:477`, replace `Arc::new(crate::host())` with `Arc::new(self::host())`.
- **Relative path adjustment**: `tests/integration/inventory.rs`: `include_str!("../../../../../formal/NokoSpec/Services/ServerAuthSandbox.lean")`.
- **Platform `#[cfg(...)]` hoisting & lint attrs**: 22 `#[cfg(unix)]` modules plus `plugin_trust` (`target_os = "macos"`); keep `#![allow(unused_imports)]` (or `#[allow(unused_imports)]` on `mod execution_launch_linked;`).
- **Self-spawning `current_exe()` update**:
  - `tests/integration/handover_owner_loss/absent_reservation.rs:156-157`: update `SCENARIO_TEST` from `"absent_reservation::unrelated_real_report_does_not_deadlock_absent_reconciliation"` to `"handover_owner_loss::absent_reservation::unrelated_real_report_does_not_deadlock_absent_reconciliation"`.

## Final Dependency Wave: Traceability Synchronization

`crates/tooling/noko-audit/src/evidence.rs` parses `rust-suites` from `cargo nextest list --workspace --locked --offline --message-format json`, constructs `<binary_key> <test_name>` for every testcase, and verifies that every `row.test_evidence` entry across `testdata/audit/traceability/*.toml` exists in that set. (None of the `rust_targets` fields in `testdata/audit/traceability/*.toml` reference `tests/*.rs` files.)

### Rewriting Rule

For every `test_evidence` entry in `testdata/audit/traceability/*.toml` (8 of 9 fragment files currently reference the 8 target crates; scan all 9):

- When `<binary_key>` is `<pkg>::<old_stem>` where `<pkg>` is one of the 8 target crates AND `<old_stem>` is one of the 351 consolidated files:
  - Rewrite `"<pkg>::<old_stem> <test_path>"` to `"<pkg>::integration <old_stem>::<test_path>"`.
- Leave unchanged:
  - Unit test entries (`"<pkg> <test_path>"`, no `::` binary suffix).
  - The 4 standalone root cutover gate binaries (`noko::contract_surface`, `noko::cli_excluded_legacy`, `noko::examples_conformance`, `noko::perf_budgets`).
  - The 4 pre-existing multi-file binaries (`noko-runner::riela_loop`, `noko-ai-agents::agent_inproc`, `noko-ai-agents::cli_and_usage`, `noko-ai-agents::codex_driver`).
  - All crates outside the 8 target crates.

### Validation

1. **Authoritative Target Prerequisite (Native Apple Silicon macOS)**:
   - `testdata/audit/traceability/vemna-plans.toml:3059` and `:3806` both cite `real_x_digest_reader_through_workflow_adapter` from `crates/services/noko-adapter/tests/x_reader_launch_smoke.rs` (gated by `#[cfg(all(target_os = "macos", target_arch = "aarch64"))]`).
   - Because `cargo nextest list` compiles and lists tests for the active host target, Wave 3's authoritative workspace test listing MUST run on native Apple Silicon macOS (`aarch64-apple-darwin`). Record the effective Rust target alongside the listing output:
     ```bash
     mise exec -- rustc -vV
     ```
     Confirm `host: aarch64-apple-darwin` before running the listing check.
2. Generate the authoritative workspace test list:
   ```bash
   mise exec -- cargo nextest list --workspace --locked --offline --message-format json > "$TMPDIR/nextest-list.json"
   ```
3. Verify concrete target-specific presence and all-fragment membership (matching `crates/tooling/noko-audit/src/evidence.rs:51-65`, where `nextest_ids` parses `rust-suites.<binary>.testcases` and joins each `<binary>` key and `<test_name>` key with a single space):
   - Confirm the sentinel testcase exists in the parsed JSON testcase map:
     ```bash
     jq -e '."rust-suites"."noko-adapter::integration".testcases | has("x_reader_launch_smoke::real_x_digest_reader_through_workflow_adapter")' "$TMPDIR/nextest-list.json"
     ```
     and verify that the reconstructed audit ID `"noko-adapter::integration x_reader_launch_smoke::real_x_digest_reader_through_workflow_adapter"` is in the reconstructed `nextest_ids` set and matches both rewritten rows in `testdata/audit/traceability/vemna-plans.toml` (`:3059`, `:3806`).
   - Verify that EVERY `test_evidence` string across ALL 9 `testdata/audit/traceability/*.toml` fragment files matches verbatim in the reconstructed `nextest_ids` set (`"<binary> <test_name>"` built from `rust-suites.<binary>.testcases`, zero missing IDs). Do NOT substitute synthetic ID lists, drop evidence rows, or relax platform `#[cfg(...)]` attributes; escalate any remaining missing baseline ID as a Wave 3 verification failure.
4. Verify `noko-audit` passes 100%:
   ```bash
   mise exec -- cargo nextest run -p noko-audit
   ```

## Rollout Order and Verification Discipline

### Wave Structure

- **Wave 1 (Parallel, Non-Overlapping Crate Plans)**:
  - 7 independent per-crate integration test consolidation plans (`noko-registry`, `noko-runner`, `noko-pkg`, `noko-ai-agents`, `noko-adapter`, `noko-server`, `noko-graphql`) plus 1 `noko-publicweb` plan (`inttests-09-noko-publicweb`) widening `crates/services/noko-publicweb/src/parser/page.rs:385` from `5` to `15` seconds.
- **Wave 2 (Root `noko` Consolidation, Depends on `inttests-08-noko-graphql`)**:
  - Root `noko` consolidation plan (`inttests-01-noko`), applying the resolved Option A amendment in [pending-integration-test-lima-selection.md](../user-qa/pending-integration-test-lima-selection.md) to `scripts/lima/linux-verify.sh:24` and verifying root `--lib` serve-resume tests (`src/composition/serve/monitor_resume_tests.rs`) against the `pub(crate)` visibility update in `crates/services/noko-graphql/tests/execution_launch/resume_fixture_support.rs`.
- **Wave 3 (Final Dependency Wave, Depends on All 8 Consolidation Plans, Native `aarch64-apple-darwin`)**:
  - Record `mise exec -- rustc -vV` (`host: aarch64-apple-darwin`), synchronize `testdata/audit/traceability/*.toml` against `cargo nextest list --workspace --locked --offline --message-format json`, verify zero missing IDs across all 9 fragments (including `noko-adapter::integration x_reader_launch_smoke::real_x_digest_reader_through_workflow_adapter`), and run `noko-audit` verification.

### Mandatory Cargo/Nextest Environment and Scope

All Cargo and Nextest commands MUST run through `mise exec --` with:

```bash
export TMPDIR="$HOME/.noko-tmp"
export CARGO_TERM_QUIET=true
export CARGO_BUILD_JOBS=4
export NEXTEST_STATUS_LEVEL=fail
export NEXTEST_FAILURE_OUTPUT=immediate-final
export NEXTEST_HIDE_PROGRESS_BAR=1
```

Keep `sccache`, default `CARGO_HOME` (`~/.cargo`), and shared `~/.builds` intact.

- **Per-crate Wave 1 and Wave 2 verification (never `--workspace`, never `--release`)**:
  - `mise exec -- cargo clippy -p <crate> --tests -- -D warnings`
  - `mise exec -- cargo nextest run -p <crate> --tests`
  - `mise exec -- cargo fmt -p <crate> -- --check`
  - For root `noko`, also confirm the 4 standalone cutover gate targets compile and list cleanly (`contract_surface`, `cli_excluded_legacy`, `examples_conformance`, `perf_budgets`), run the root serve-resume regression check (`mise exec -- cargo nextest run -p noko --lib -E 'test(admitted_system_resume_notifies_monitor_and_remote_resume_is_denied) | test(local_serve_rerun_creates_admitted_successor)'`), and run the post-approval Lima filter verification checks defined in [pending-integration-test-lima-selection.md](../user-qa/pending-integration-test-lima-selection.md).
  - For `noko-graphql`, also run the shared `resume_fixture_support` integration regression check (`mise exec -- cargo nextest run -p noko-graphql --test integration -E 'test(/^execution_launch::|^execution_continuation::|^execution_launch_controls::/)'`).
  - For `noko-publicweb`: `mise exec -- cargo nextest run -p noko-publicweb -E 'test(overlapping_regions_charge_one_shared_work_budget)'` plus `mise exec -- cargo clippy -p noko-publicweb --tests -- -D warnings` and `mise exec -- cargo fmt -p noko-publicweb -- --check`.
  - In fix rounds, rerun only previously failing tests via `-E 'test(...)'`.
- **Git & Privacy Gate**:
  - Local commits only (`gitPush: false`, `allowGitPush: false`).
  - Author/committer identity must use the owner's GitHub noreply identity (`19628687+tacogips@users.noreply.github.com`), pass the staged-index private email scan (`[[:alnum:]._%+-]+@tacogips[.]me`), and contain zero AI attribution or `Co-Authored-By` trailers.

## References

- [design-verification-cutover.md](design-verification-cutover.md): Cutover gate inventory, traceability ledger schema, and Section 5.2.5 load-flake notes (`noko-publicweb` page budget).
- [pending-integration-test-lima-selection.md](../user-qa/pending-integration-test-lima-selection.md): Resolved scope approval (Option A Approved) for narrowing `scripts/lima/linux-verify.sh:24` privileged selection after root `noko` consolidation.
- [notes.md](notes.md): Index entry linking to this specification.
