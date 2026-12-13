# Audit Traceability Synchronization Implementation Plan

**Plan ID**: `inttests-10-audit-traceability`
**Status**: Completed
**Wave**: 3 (final dependency wave; depends on all 8 crate consolidation plans `inttests-01-noko` through `inttests-08-noko-graphql`)
**Design Reference**: [design-integration-test-consolidation.md](../../design-docs/specs/design-integration-test-consolidation.md#final-dependency-wave-traceability-synchronization)
**Created**: 2026-12-13
**Last Updated**: 2026-12-13
**Write Paths**: `testdata/audit/traceability`, `impl-plans/active/inttests-10-audit-traceability.md`, `target/inttests-10-audit-traceability-verification.log`
**Shared Paths**: none
**Artifact Roots**: `target/inttests-10-audit-traceability-verification.log`

## Intent and Repository Context

Synchronize all affected `test_evidence` strings across the 9 fragment files under `testdata/audit/traceability/*.toml` after all 8 crate integration-test consolidations complete. `crates/tooling/noko-audit/src/evidence.rs:41-68,124` parses `rust-suites.<binary>.testcases` from `cargo nextest list --workspace --locked --offline --message-format json`, constructs `format!("{binary} {name}")` for every testcase, and verifies that every `row.test_evidence` entry exists verbatim in that reconstructed set.

Because `testdata/audit/traceability/vemna-plans.toml:3059` and `:3806` cite `real_x_digest_reader_through_workflow_adapter` from `crates/services/noko-adapter/tests/integration/x_reader_launch_smoke.rs` (gated on `all(target_os = "macos", target_arch = "aarch64")`), the authoritative Wave 3 (final dependency wave) listing MUST run on native Apple Silicon macOS (`aarch64-apple-darwin`).

## Non-Goals and Forbidden Changes

- NEVER modify `.gitleaks.toml`, `testdata/audit/signoff.toml`, `testdata/audit/matrix.toml`, `testdata/audit/live-evidence.toml`, `testdata/audit/traceability.toml`, `Cargo.toml`, `Cargo.lock`, or any `.rs` file.
- NEVER drop, weaken, or comment out any `[[row]]` or `test_evidence` entry, NEVER substitute synthetic ID lists, and NEVER run `--workspace` test execution (`nextest list --workspace` lists only; test execution is scoped strictly to `-p noko-audit`).
- NEVER run `--release` builds or git commands.

## Existing Code Patterns to Imitate

- Exact audit ID reconstruction logic: `crates/tooling/noko-audit/src/evidence.rs:41-68` (`nextest_ids`).
- Traceability fragment format: `testdata/audit/traceability/cli.toml`, `testdata/audit/traceability/vemna-plans.toml:3059,3806`.

## Target Files, Exact Symbols, and Rewrite Contract

### 1. Target Fragment Files (`testdata/audit/traceability/*.toml`)

Inspect all 9 files (8 currently reference the 8 consolidated crates):
- `testdata/audit/traceability/cli.toml`
- `testdata/audit/traceability/subsystem-units.toml`
- `testdata/audit/traceability/vemna-cli.toml`
- `testdata/audit/traceability/vemna-core-services.toml`
- `testdata/audit/traceability/vemna-delta-app-infra.toml`
- `testdata/audit/traceability/vemna-gateways.toml`
- `testdata/audit/traceability/vemna-inventory-reconcile.toml`
- `testdata/audit/traceability/vemna-plans.toml`
- `testdata/audit/traceability/web-desktop.toml`

### 2. Deterministic Rewriting Rules

For each `test_evidence` entry `"<binary_key> <test_path>"`:
- **Rewrite** when `<binary_key>` is `<pkg>::<old_stem>`, `<pkg>` is one of `{noko, noko-registry, noko-runner, noko-pkg, noko-ai-agents, noko-adapter, noko-server, noko-graphql}`, AND `<old_stem>` is one of the 351 consolidated modules:
  - Replace `"<pkg>::<old_stem> <test_path>"` with `"<pkg>::integration <old_stem>::<test_path>"`.
  - Concrete sentinel example (`vemna-plans.toml:3059` and `:3806`):
    `"noko-adapter::x_reader_launch_smoke real_x_digest_reader_through_workflow_adapter"` -> `"noko-adapter::integration x_reader_launch_smoke::real_x_digest_reader_through_workflow_adapter"`.
- **Leave unchanged**:
  - Unit tests (`"<pkg> <test_path>"`, no `::` binary suffix).
  - The 4 standalone root cutover gates (`noko::contract_surface`, `noko::cli_excluded_legacy`, `noko::examples_conformance`, `noko::perf_budgets`).
  - The 4 pre-existing multi-file binaries (`noko-runner::riela_loop`, `noko-ai-agents::agent_inproc`, `noko-ai-agents::cli_and_usage`, `noko-ai-agents::codex_driver`).
  - All crates outside the 8 target crates.
  - All `rust_targets`, `id`, `origin`, `category`, `disposition`, `plan_ref`, and `lean_spec` fields.

### 3. Authoritative Target & Reconstructed-ID Membership Verification

1. Confirm native Apple Silicon macOS target: `mise exec -- rustc -vV` must report `host: aarch64-apple-darwin`.
2. Generate authoritative listing into `$TMPDIR/nextest-list.json` via `mise exec -- cargo nextest list --workspace --locked --offline --message-format json > "$TMPDIR/nextest-list.json"`.
3. Check the parsed JSON testcase map for the Apple Silicon sentinel:
   `jq -e '."rust-suites"."noko-adapter::integration".testcases | has("x_reader_launch_smoke::real_x_digest_reader_through_workflow_adapter")' "$TMPDIR/nextest-list.json"`
4. Reconstruct the exact `nextest_ids` set (`"<binary> <test_name>"` from `rust-suites.<binary>.testcases`, matching `crates/tooling/noko-audit/src/evidence.rs:51-65`) and assert:
   - `"noko-adapter::integration x_reader_launch_smoke::real_x_digest_reader_through_workflow_adapter"` is in the reconstructed set and matches both `vemna-plans.toml:3059` and `:3806`.
   - Zero `test_evidence` entries across all 9 `testdata/audit/traceability/*.toml` files are missing from the reconstructed `nextest_ids` set.
   - Escalate any missing baseline ID as a verification failure without dropping evidence.

## Pitfalls and Invariants

- **Do NOT grep the joined string in raw JSON**: Raw `nextest-list.json` stores `noko-adapter::integration` and `x_reader_launch_smoke::real_x_digest_reader_through_workflow_adapter` as nested JSON keys, not a space-joined string. Always parse `rust-suites.<binary>.testcases` and join with a space (or check via `jq` on `.testcases | has(...)`).
- **Preserve TOML formatting and comments**: Rewrite only the affected `test_evidence` string literals in place; do not reorder rows or strip comments.
- **No synthetic test lists**: Only the real output of `cargo nextest list --workspace --locked --offline --message-format json` on `aarch64-apple-darwin` is valid evidence.

## Task Breakdown and Status

| Task | Description | Status |
| --- | --- | --- |
| T1 | Verify `mise exec -- rustc -vV` reports `host: aarch64-apple-darwin` and generate `$TMPDIR/nextest-list.json` via `cargo nextest list --workspace --locked --offline --message-format json` | COMPLETED |
| T2 | Verify Apple Silicon sentinel via `jq -e` lookup in `rust-suites."noko-adapter::integration".testcases` | COMPLETED |
| T3 | Rewrite all affected `test_evidence` strings across `testdata/audit/traceability/*.toml` in place while preserving standalone gates, pre-existing multi-file binaries, unit tests, and TOML formatting | COMPLETED |
| T4 | Verify zero missing `test_evidence` IDs across all 9 fragments against the reconstructed `nextest_ids` set and run `mise exec -- cargo nextest run -p noko-audit`; update Progress Log | COMPLETED |

## Verification Commands and Expected Evidence

Run in foreground with:
```bash
export TMPDIR="$HOME/.noko-tmp" CARGO_TERM_QUIET=true CARGO_BUILD_JOBS=4 NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1
```

1. **Authoritative target check**:
   - `mise exec -- rustc -vV | grep '^host:'` -> `host: aarch64-apple-darwin`.
2. **Authoritative workspace nextest list**:
   - `mkdir -p "$TMPDIR" && mise exec -- cargo nextest list --workspace --locked --offline --message-format json > "$TMPDIR/nextest-list.json"` -> exit 0, valid non-empty JSON.
3. **Parsed JSON sentinel lookup**:
   - `jq -e '."rust-suites"."noko-adapter::integration".testcases | has("x_reader_launch_smoke::real_x_digest_reader_through_workflow_adapter")' "$TMPDIR/nextest-list.json"` -> exit 0, prints `true`.
4. **All-9-fragment reconstructed `nextest_ids` membership check (verified `tomllib`-capable interpreter)**:
   - Default macOS `/usr/bin/python3` (3.9.6) lacks `tomllib`; use `/opt/homebrew/bin/python3 -B` (verified Python 3.11+ with `tomllib` on this host):
     - `/opt/homebrew/bin/python3 -B -c 'import tomllib'` -> exit 0.
     - `/opt/homebrew/bin/python3 -B -c 'import glob, json, os, pathlib, tomllib; tmpdir = pathlib.Path(os.environ.get("TMPDIR", str(pathlib.Path.home() / ".noko-tmp"))); data = json.load(open(tmpdir / "nextest-list.json")); ids = {f"{b} {t}" for b, s in data["rust-suites"].items() for t in s["testcases"]}; sentinel = "noko-adapter::integration x_reader_launch_smoke::real_x_digest_reader_through_workflow_adapter"; assert sentinel in ids; paths = sorted(glob.glob("testdata/audit/traceability/*.toml")); assert len(paths) == 9, f"expected 9 fragments, got {len(paths)}"; sentinel_rows = {"vemna-plan:active:p7-cli4-x-youtube-collect.md", "vemna-plan:active:p7-cli3-addons.md"}; matched_sentinel_rows = set(); missing = []; [matched_sentinel_rows.add(r["id"]) for r in tomllib.load(open("testdata/audit/traceability/vemna-plans.toml", "rb")).get("row", []) if r["id"] in sentinel_rows and sentinel in r.get("test_evidence", [])]; assert matched_sentinel_rows == sentinel_rows, f"sentinel rows mismatch: {matched_sentinel_rows}"; [missing.append((p, r["id"], e)) for p in paths for r in tomllib.load(open(p, "rb")).get("row", []) for e in r.get("test_evidence", []) if e not in ids]; assert not missing, f"missing: {missing[:10]}"; print(f"verified {len(ids)} nextest ids across {len(paths)} fragments, 2/2 sentinel rows matched, 0 missing")'` -> exit 0.
5. **Audit test suite (100% pass)**:
   - `mise exec -- cargo nextest run -p noko-audit` -> exit 0, 100% tests pass.

## Completion Criteria

- [x] `mise exec -- rustc -vV` confirmed `host: aarch64-apple-darwin`
- [x] Sentinel lookup in `rust-suites."noko-adapter::integration".testcases` succeeded and both `vemna-plans.toml` rows (`:3059`, `:3806`) match the reconstructed ID
- [x] Verified `tomllib`-capable interpreter (`/opt/homebrew/bin/python3 -B`) confirmed zero missing `test_evidence` IDs across all 9 `testdata/audit/traceability/*.toml` files and exact matches on both `vemna-plans.toml` sentinel rows (`vemna-plan:active:p7-cli4-x-youtube-collect.md`, `vemna-plan:active:p7-cli3-addons.md`) against reconstructed `nextest_ids`
- [x] `mise exec -- cargo nextest run -p noko-audit` passes 100% (exit 0)
- [x] All protected files remain untouched
- [x] Hash-bound verification log written to authorized `target/inttests-10-audit-traceability-verification.log` (and per-command logs under `tmp/inttests-consolidation/inttests-10-audit-traceability/`)
- [x] Progress Log updated

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 1)

- **Decision (Proactive verification log path authorization)**: To prevent the remaining pending Wave 3 plan from hitting the same hash-bound verification log scope blocker encountered by `inttests-05-noko-ai-agents`, authorize the exact repository-relative file path `target/inttests-10-audit-traceability-verification.log` in both `writePaths` and `artifactRoots` of `inttests-10-audit-traceability`. Plan-local per-command verification logs under `tmp/inttests-consolidation/inttests-10-audit-traceability/` (within manifest `evidenceRoot`) remain equally authorized and accepted. All 8 crate dependencies (`inttests-01-noko` through `inttests-08-noko-graphql`) remain intact (`inttests-01..04`, `06..08` are recorded in `acceptedDependencies`; `inttests-05-noko-ai-agents` runs in the preceding pending wave).

## Progress Log

### Session: 2026-12-13
**Tasks Completed**: Plan created
**Blockers**: Depends on all 8 crate consolidation plans (`inttests-01-noko`..`inttests-08-noko-graphql`)
**Notes**: Final dependency wave; runs on native Apple Silicon macOS.

### Session: 2026-12-13 — implementation
**Tasks Completed**: T1–T4. Rewrote affected evidence IDs in eight fragments against the native workspace listing; all nine fragments verified with zero missing IDs and both sentinel rows matched. `noko-audit` passed 74 tests (1 skipped). Protected paths were unchanged.
**Evidence**: `tmp/inttests-consolidation/inttests-10-audit-traceability/` and `target/inttests-10-audit-traceability-verification.log`. Formal review and final integration remain downstream.
