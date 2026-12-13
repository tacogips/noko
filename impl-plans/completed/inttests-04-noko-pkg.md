# `noko-pkg` Integration Test Consolidation Implementation Plan

**Plan ID**: `inttests-04-noko-pkg`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies)
**Design Reference**: [design-integration-test-consolidation.md](../../design-docs/specs/design-integration-test-consolidation.md#4-noko-pkg-cratescorenoko-pkgtests)
**Created**: 2026-12-13
**Last Updated**: 2026-12-13
**Write Paths**: `crates/core/noko-pkg/tests`, `impl-plans/active/inttests-04-noko-pkg.md`
**Shared Paths**: none

## Intent and Repository Context

Consolidate all 31 standalone top-level integration test files (`crates/core/noko-pkg/tests/*.rs`) in `noko-pkg` (`0.1.0`) into one `crates/core/noko-pkg/tests/integration/main.rs` binary (`noko-pkg::integration`), eliminating 30 linked test binaries while keeping all tests isolated per process under `cargo nextest`.

## Non-Goals and Forbidden Changes

- NEVER modify `.gitleaks.toml`, `testdata/audit/signoff.toml`, `testdata/audit/matrix.toml`, `Cargo.toml`, `Cargo.lock`, `crates/core/noko-pkg/src/`, or `testdata/audit/traceability/*.toml`.
- NEVER run `--workspace` tests, `--release` builds, broad `cargo fmt` without `-p noko-pkg`, or git commands.

## Existing Code Patterns to Imitate

- Multi-file integration binary root: `crates/ai-agents/noko-ai-agents/tests/codex_driver/main.rs:1-15`.

## Target Files, Exact Symbols, and Wiring Contract

### 1. Create `crates/core/noko-pkg/tests/integration/main.rs`

- Place `#![forbid(unsafe_code)]` at line 1.
- Declare all 31 moved modules (`mod <stem>;`) alphabetically.
- Hoist `#![cfg(unix)]` onto `#[cfg(unix)] mod <stem>;` in `main.rs` for all 22 unix-gated modules:
  `archive_contract`, `archive_package`, `git_cancellation_contract`, `installed_integrity`, `integrity_contract`, `manifest_contract`, `materialize_contract`, `package_store_contract`, `package_store_followups`, `plugin_release_materialize`, `pluginverify_contract`, `private_receipt_preflight`, `publish_admission_contract`, `publish_contract`, `publish_git_ownership_contract`, `reader_isolation_contract`, `registry_index`, `riela_packages`, `runner_contract`, `scanner_contract`, `skills_contract`, `store_lock_contract`.

### 2. Move All 31 Top-Level `.rs` Files and Update Relative Paths

- Move all 31 `crates/core/noko-pkg/tests/*.rs` files into `crates/core/noko-pkg/tests/integration/<stem>.rs`.
- Remove `#![cfg(unix)]` from the 22 moved child files after hoisting to `main.rs`.
- Update relative path depth in 2 files:
  - `tests/integration/github_contract.rs`: `#[path = "../src/github.rs"] mod github;` -> `#[path = "../../src/github.rs"] mod github;`.
  - `tests/integration/plugin_manifest_events.rs` (line 26): `include_str!("../../../plugins/webhooky/noko-plugin.toml")` -> `include_str!("../../../../plugins/webhooky/noko-plugin.toml")`.

## Pitfalls and Invariants

- **Near-1000-line files**: Watch `publish_contract.rs` (958 lines) and `registry_index.rs` (950 lines). Every touched `.rs` file MUST remain `< 1,000` lines.
- **No remaining top-level `.rs` files**: Zero `.rs` files may remain directly under `crates/core/noko-pkg/tests/`.

## Task Breakdown and Status

| Task | Description | Status |
| --- | --- | --- |
| T1 | Move all 31 `tests/*.rs` files into `tests/integration/` | DONE |
| T2 | Create `tests/integration/main.rs` with `#![forbid(unsafe_code)]` and all 31 `mod` declarations (22 with `#[cfg(unix)]`), removing `#![cfg(unix)]` from child files | DONE |
| T3 | Update relative paths in `github_contract.rs` and `plugin_manifest_events.rs` | DONE |
| T4 | Run scoped clippy, nextest, fmt, layout, and line-count verification; update Progress Log | DONE |

## Verification Commands and Expected Evidence

Run in foreground with:
```bash
export TMPDIR="$HOME/.noko-tmp" CARGO_TERM_QUIET=true CARGO_BUILD_JOBS=4 NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1
```

1. **Layout & line counts**:
   - `find crates/core/noko-pkg/tests -maxdepth 1 -name '*.rs'` -> empty output.
   - `wc -l crates/core/noko-pkg/tests/integration/main.rs crates/core/noko-pkg/tests/integration/*.rs` -> every file `< 1000` lines.
2. **Lint**:
   - `mise exec -- cargo clippy -p noko-pkg --tests -- -D warnings` -> exit 0, zero warnings.
3. **Tests**:
   - `mise exec -- cargo nextest run -p noko-pkg --tests` -> exit 0, all tests pass under `noko-pkg::integration`.
4. **Formatting**:
   - `mise exec -- cargo fmt -p noko-pkg -- --check` -> exit 0.

## Completion Criteria

- [x] Zero top-level `.rs` files remain in `crates/core/noko-pkg/tests/`
- [x] All 31 modules live under `crates/core/noko-pkg/tests/integration/`
- [x] `#![forbid(unsafe_code)]` is at `tests/integration/main.rs` and every touched `.rs` file is `< 1,000` lines
- [x] Scoped clippy, nextest, and fmt checks pass with exit 0
- [x] Progress Log updated

## Progress Log

### Session: 2026-12-13
**Tasks Completed**: Plan created
**Blockers**: None
**Notes**: Independent Wave 1 plan.

### Session: 2026-12-13 — implementation
**Tasks Completed**: T1–T4. Moved 31 modules, hoisted 22 Unix gates, corrected two relative paths, and verified the package.
**Verification**: Scoped Clippy and rustfmt passed; nextest passed 363 tests. Layout contains no top-level Rust tests and all touched Rust files are below 1,000 lines. Complete logs are in `tmp/inttests-consolidation/inttests-04-noko-pkg/`.
**Notes**: Formal review and workflow finalization remain downstream. Verification ran on the shared working tree.
