# `noko-server` Integration Test Consolidation Implementation Plan

**Plan ID**: `inttests-07-noko-server`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies)
**Design Reference**: [design-integration-test-consolidation.md](../../design-docs/specs/design-integration-test-consolidation.md#7-noko-server-cratesservicesnoko-servertests)
**Created**: 2026-12-13
**Last Updated**: 2026-12-13
**Write Paths**: `crates/services/noko-server/tests`, `impl-plans/active/inttests-07-noko-server.md`
**Shared Paths**: none

## Intent and Repository Context

Consolidate all 27 standalone top-level integration test files (`crates/services/noko-server/tests/*.rs`) in `noko-server` (`0.1.0`) into one `crates/services/noko-server/tests/integration/main.rs` binary (`noko-server::integration`), while retaining `src/`-included directories at `tests/` (`media_durability/recovery.rs`, `support/`, `fixtures/`), declaring shared `catalog_fixture` once at `tests/integration/main.rs`, and updating two relative include paths and two self-spawning `current_exe()` child-test filters.

## Non-Goals and Forbidden Changes

- NEVER modify `.gitleaks.toml`, `testdata/audit/signoff.toml`, `testdata/audit/matrix.toml`, `Cargo.toml`, `Cargo.lock`, `crates/services/noko-server/src/`, `testdata/audit/live-evidence.toml`, or `testdata/audit/traceability/*.toml`.
- NEVER move `crates/services/noko-server/tests/media_durability/recovery.rs` (`src/builtin_execution/media/custody/recovery.rs:276` includes `../../../../tests/media_durability/recovery.rs`; `media_durability.rs` does NOT declare `mod recovery;`).
- NEVER move `crates/services/noko-server/tests/support/` or `crates/services/noko-server/tests/fixtures/` (`src/builtin_execution/media/tools.rs:411` includes `../../../tests/support/container_media_tools.rs`, which reads `../fixtures/media/synthetic-av.mkv` and `SHA256SUMS`).
- NEVER run `--workspace` tests, `--release` builds, broad `cargo fmt` without `-p noko-server`, or git commands.

## Existing Code Patterns to Imitate

- Multi-file integration binary root: `crates/ai-agents/noko-ai-agents/tests/codex_driver/main.rs:1-15`.
- Existing `crate::catalog_fixture::CatalogFixture` consumer: `crates/services/noko-server/tests/catalog_builtin_state/state.rs:1`.

## Target Files, Exact Symbols, and Wiring Contract

### 1. Create `crates/services/noko-server/tests/integration/main.rs`

```rust
#![forbid(unsafe_code)]

#[cfg(unix)]
#[path = "../support/catalog_fixture.rs"]
pub(crate) mod catalog_fixture;
```

- Declare all 27 moved modules (`mod <stem>;`) alphabetically.
- Hoist `#![cfg(unix)]` onto `#[cfg(unix)] mod <stem>;` in `main.rs` for all 19 unix-gated modules:
  `api_keys`, `builtin_host`, `catalog_builtin_cache`, `catalog_builtin_data`, `catalog_builtin_fixture_smoke`, `catalog_builtin_signals`, `catalog_builtin_state`, `configuration`, `listener_unix`, `media_durability`, `p11_openrouter_decisions_workflow`, `p7_typesafe_workflow`, `passkey_http`, `passkey_users`, `passkeys`, `phase6_domains_http`, `production_principals`, `routine_http`, `work_interrupted_branch`.

### 2. Move 27 Top-Level `.rs` Files and 5 Companion Directories

- Move all 27 `crates/services/noko-server/tests/*.rs` files into `crates/services/noko-server/tests/integration/<stem>.rs`.
- Move ONLY these 5 companion directories into `crates/services/noko-server/tests/integration/`: `builtin_host/`, `catalog_builtin_data/`, `catalog_builtin_state/`, `phase6_domains_http/`, `production_principals/`.
- Keep `media_durability/recovery.rs`, `support/`, and `fixtures/` in place under `crates/services/noko-server/tests/`.
- Remove duplicate `#![forbid(unsafe_code)]` (2 files) and hoisted `#![cfg(unix)]` (19 files) from moved child files.
- Replace shared `catalog_fixture` declarations using the two distinct patterns in the 7 consumer files:
  - In the 5 direct `#[path]` consumers (`catalog_builtin_cache.rs`, `catalog_builtin_data.rs`, `catalog_builtin_fixture_smoke.rs`, `catalog_builtin_signals.rs`, `catalog_builtin_state.rs`), replace `#[path = "support/catalog_fixture.rs"] mod catalog_fixture;` with `use crate::catalog_fixture;`.
  - In the 2 inline-module consumers (`p11_openrouter_decisions_workflow.rs:2-4,15` and `p7_typesafe_workflow.rs:3-5,14`), remove the inline `mod support { pub mod catalog_fixture; }` block and replace `use support::catalog_fixture::CatalogFixture;` with `use crate::catalog_fixture::CatalogFixture;`.
  - Leave `tests/integration/catalog_builtin_state/state.rs:1` (`use crate::catalog_fixture::CatalogFixture;`) unchanged; it resolves automatically against the single `catalog_fixture` declaration in `tests/integration/main.rs`.

### 3. Relative Path and Self-Spawn Updates

- `tests/integration/catalog_claimed_launch.rs` (line 59): update `include_str!("../../../../tests/fixtures/run/simple/workflow.json")` -> `include_str!("../../../../../tests/fixtures/run/simple/workflow.json")`.
- `tests/integration/passkeys.rs` (line 634): update `include_bytes!("fixtures/webauthn-rs256-test-only.pkcs1.der")` -> `include_bytes!("../fixtures/webauthn-rs256-test-only.pkcs1.der")`.
- `tests/integration/media_durability.rs` (line 75): update `"media_binding_store_child_verifies_winner"` -> `"media_durability::media_binding_store_child_verifies_winner"`.
- `tests/integration/phase6_domains_http/inline_builtin/cancellation_test.rs` (line 153): update `"inline_builtin::cancellation_test::unverified_native_stop_retains_custody_in_isolated_process"` -> `"phase6_domains_http::inline_builtin::cancellation_test::unverified_native_stop_retains_custody_in_isolated_process"`.

## Pitfalls and Invariants

- **Do NOT move `tests/media_durability/`**: Even though `media_durability.rs` moves into `tests/integration/media_durability.rs`, `tests/media_durability/recovery.rs` belongs to `src/builtin_execution/media/custody/recovery.rs:276` and must stay at `tests/media_durability/recovery.rs`.
- **Near-1000-line files**: Watch `passkeys.rs` (957 lines), `production_principals.rs` (945 lines), and `catalog_claimed_launch.rs` (940 lines). Every touched `.rs` file MUST remain `< 1,000` lines.
- **Verify `src/` unit-test compilation still works**: Running `cargo clippy -p noko-server --tests -- -D warnings` (or `--all-targets`) compiles `src/` unit tests as well, proving retained `media_durability/recovery.rs`, `support/container_media_tools.rs`, and `fixtures/media/` paths remain intact.

## Task Breakdown and Status

| Task | Description | Status |
| --- | --- | --- |
| T1 | Move 27 `tests/*.rs` files and 5 companion directories into `tests/integration/` while keeping `media_durability/recovery.rs`, `support/`, and `fixtures/` in place | COMPLETED |
| T2 | Create `tests/integration/main.rs` with `#![forbid(unsafe_code)]`, shared `catalog_fixture`, and all 27 `mod` declarations (19 with `#[cfg(unix)]`), removing inner `#![cfg(unix)]` / duplicate `#![forbid(unsafe_code)]` from child files | COMPLETED |
| T3 | Replace `#[path = "support/catalog_fixture.rs"] mod catalog_fixture;` with `use crate::catalog_fixture;` in the 5 direct consumers, replace inline `mod support { pub mod catalog_fixture; }` + `use support::catalog_fixture::CatalogFixture;` with `use crate::catalog_fixture::CatalogFixture;` in `p11_openrouter_decisions_workflow.rs` and `p7_typesafe_workflow.rs`, adjust `include_str!`/`include_bytes!` in `catalog_claimed_launch.rs` and `passkeys.rs`, and update self-spawn `--exact` prefixes in `media_durability.rs` and `cancellation_test.rs` | COMPLETED |
| T4 | Run scoped clippy, nextest, fmt, layout, and line-count verification; update Progress Log | COMPLETED |

## Verification Commands and Expected Evidence

Run in foreground with:
```bash
export TMPDIR="$HOME/.noko-tmp" CARGO_TERM_QUIET=true CARGO_BUILD_JOBS=4 NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1
```

1. **Layout & retained paths**:
   - `find crates/services/noko-server/tests -maxdepth 1 -name '*.rs'` -> empty output.
   - `test -f crates/services/noko-server/tests/media_durability/recovery.rs && test -f crates/services/noko-server/tests/support/container_media_tools.rs && test -f crates/services/noko-server/tests/fixtures/media/SHA256SUMS` -> exit 0.
   - `wc -l crates/services/noko-server/tests/integration/main.rs crates/services/noko-server/tests/integration/*.rs` -> every file `< 1000` lines.
2. **Lint (also checks `src/` unit-test inclusions)**:
   - `mise exec -- cargo clippy -p noko-server --tests -- -D warnings` -> exit 0, zero warnings.
3. **Tests**:
   - `mise exec -- cargo nextest list -p noko-server --test integration -E 'test(/^p11_openrouter_decisions_workflow::|^p7_typesafe_workflow::/)'` -> exit 0; lists testcases from both relocated modules.
   - `mise exec -- cargo nextest run -p noko-server --tests` -> exit 0; all tests pass under `noko-server::integration` (including `media_durability::*` and `phase6_domains_http::inline_builtin::cancellation_test::*`).
4. **Formatting**:
   - `mise exec -- cargo fmt -p noko-server -- --check` -> exit 0.

## Completion Criteria

- [x] Zero top-level `.rs` files remain in `crates/services/noko-server/tests/`
- [x] `media_durability/recovery.rs`, `support/`, and `fixtures/` remain untouched at `crates/services/noko-server/tests/`
- [x] Shared `catalog_fixture` is declared once in `tests/integration/main.rs`, imported in the 5 direct consumers (the state child imports it directly) and via `use crate::catalog_fixture::CatalogFixture;` (with inline `mod support` removed) in `p11_openrouter_decisions_workflow.rs` and `p7_typesafe_workflow.rs`
- [x] Both `current_exe()` self-spawning filters and both `include_str!`/`include_bytes!` depths are updated and pass
- [x] `#![forbid(unsafe_code)]` is at `tests/integration/main.rs` and every touched `.rs` file is `< 1,000` lines
- [x] Scoped clippy, nextest, and fmt checks pass with exit 0
- [x] Progress Log updated

## Progress Log

### Session: 2026-12-13
**Tasks Completed**: Plan created
**Blockers**: None
**Notes**: Independent Wave 1 plan.

### Session: 2026-12-13 — Implementation
**Tasks Completed**: T1–T4. Consolidated 27 test files and five companion directories, retained source-included fixtures, fixed include paths and child selectors, and asserted the media child ran.
**Verification**: Scoped clippy and fmt passed; nextest listing found both workflow modules; final scoped nextest passed 464 tests, with 3 skipped. Initial run had five SDK setup timeouts; all five passed on focused rerun before the final aggregate passed. Logs: `tmp/inttests-consolidation/inttests-07-noko-server/`.
**Notes**: `catalog_builtin_state/state.rs` imports the shared fixture directly; omitting the unused parent import is required by clippy. Formal review and workflow finalization remain downstream.
