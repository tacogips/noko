# `noko-ai-agents` Integration Test Consolidation Implementation Plan

**Plan ID**: `inttests-05-noko-ai-agents`
**Status**: Ready
**Wave**: 1 (parallel, no dependencies)
**Design Reference**: [design-integration-test-consolidation.md](../../design-docs/specs/design-integration-test-consolidation.md#5-noko-ai-agents-cratesai-agentsnoko-ai-agentstests)
**Created**: 2026-12-13
**Last Updated**: 2026-12-13
**Write Paths**: `crates/ai-agents/noko-ai-agents/tests`, `impl-plans/active/inttests-05-noko-ai-agents.md`
**Shared Paths**: none

## Intent and Repository Context

Consolidate all 35 standalone top-level integration test files (`crates/ai-agents/noko-ai-agents/tests/*.rs`) in `noko-ai-agents` (`0.1.0`) into one `crates/ai-agents/noko-ai-agents/tests/integration/main.rs` binary (`noko-ai-agents::integration`), while retaining the 3 pre-existing multi-file binaries (`agent_inproc/`, `cli_and_usage/`, `codex_driver/`), `live-launchers/`, and the `*-live-smoke.sh` scripts at `tests/` (updating `pi-live-smoke.sh:103` to target the consolidated binary and verifying offline that all 5 `models_<provider>::live_<provider>_model_listing` ignored tests remain selectable under `--test integration`; `README.md:322-340` remains outside active worker write scope until explicit owner authorization is supplied).

## Non-Goals and Forbidden Changes

- NEVER modify `.gitleaks.toml`, `testdata/audit/signoff.toml`, `testdata/audit/matrix.toml`, `Cargo.toml`, `Cargo.lock`, `crates/ai-agents/noko-ai-agents/src/`, `testdata/audit/live-evidence.toml`, or `testdata/audit/traceability/*.toml`.
- NEVER modify `README.md` in active worker execution until explicit owner authorization amends `writePaths` for lines 322-340; preserve the five `#[ignore]` test attributes, `NOKO_TEST_LIVE_<PROVIDER>=1` opt-in variables, and exact test names under `models_<provider>::live_<provider>_model_listing`.
- NEVER move or edit `agent_inproc/`, `cli_and_usage/`, `codex_driver/`, or `live-launchers/` (`opencode_live.rs:133` and `pi_live.rs:134` look up `crates/ai-agents/noko-ai-agents/tests/live-launchers/...`).
- NEVER run `--workspace` tests, `--release` builds, broad `cargo fmt` without `-p noko-ai-agents`, live network tests, or git commands.

## Existing Code Patterns to Imitate

- Existing multi-file integration binary in this crate: `crates/ai-agents/noko-ai-agents/tests/codex_driver/main.rs:1-15`.
- Nextest filter invocation in sibling live smoke scripts: `crates/ai-agents/noko-ai-agents/tests/opencode-live-smoke.sh:57`.

## Target Files, Exact Symbols, and Wiring Contract

### 1. Create `crates/ai-agents/noko-ai-agents/tests/integration/main.rs`

- Place `#![forbid(unsafe_code)]` at line 1.
- Declare all 35 moved modules (`mod <stem>;`) alphabetically.
- Hoist `#![cfg(unix)]` onto `#[cfg(unix)] mod <stem>;` in `main.rs` for all 6 unix-gated modules:
  `acp_external`, `antigravity_wire`, `kiro_live`, `opencode_live`, `pi_live`, `pi_rpc`.

### 2. Move All 35 Top-Level `.rs` Files and 2 Companion Directories

- Move all 35 `crates/ai-agents/noko-ai-agents/tests/*.rs` files into `crates/ai-agents/noko-ai-agents/tests/integration/<stem>.rs`.
- Move companion directories `acp_external/` and `pi_rpc/` into `crates/ai-agents/noko-ai-agents/tests/integration/`.
- Leave `agent_inproc/`, `cli_and_usage/`, `codex_driver/`, `live-launchers/`, and all four `*-live-smoke.sh` scripts in place under `crates/ai-agents/noko-ai-agents/tests/`.
- Remove `#![cfg(unix)]` from the 6 moved child files after hoisting to `main.rs`.
- In `tests/integration/acp_external.rs` (currently 997 lines): remove `#![cfg(unix)]` and simplify the four `#[path = "acp_external/<submod>.rs"] mod <submod>;` declarations to `mod acp_wire_regressions;`, `mod handoff_size;`, `mod opencode_acp;`, `mod questions;` (reduces file length to ~992 lines, safely `< 1,000`).

### 3. Auxiliary Smoke Script Update and Proposed `README.md` Amendment

- `crates/ai-agents/noko-ai-agents/tests/pi-live-smoke.sh` (line 103): replace `--test pi_live` with `--test integration -E 'test(/^pi_live::/)'`.
- **Proposed narrow amendment (`README.md:322-340`, NOT authorized in active `writePaths`)**: Do NOT edit `README.md` unless the owner explicitly authorizes lines 322-340 in the effective workflow input. Once authorized, update only those 5 `noko-ai-agents` model-listing live-smoke commands from `--test models_<provider>` / `--ignored --exact live_<provider>_model_listing` to `--test integration` / `--ignored --exact models_<provider>::live_<provider>_model_listing`, preserving each provider's opt-in variable verbatim:
  - `NOKO_TEST_LIVE_OPENROUTER=1`: `--test integration` and `-- --ignored --exact models_openrouter::live_openrouter_model_listing`
  - `NOKO_TEST_LIVE_OPENAI=1`: `--test integration` and `-- --ignored --exact models_openai::live_openai_model_listing`
  - `NOKO_TEST_LIVE_ANTHROPIC=1`: `--test integration` and `-- --ignored --exact models_anthropic::live_anthropic_model_listing`
  - `NOKO_TEST_LIVE_GEMINI=1`: `--test integration` and `-- --ignored --exact models_gemini::live_gemini_model_listing`
  - `NOKO_TEST_LIVE_CURSOR=1`: `--test integration` and `-- --ignored --exact models_cursor::live_cursor_model_listing`

## Pitfalls and Invariants

- **Strict `< 1,000` lines on `acp_external.rs`**: Starts at 997 lines; do NOT add lines that push it to 1,000+. Simplifying its 4 `#[path]` attributes and hoisting `#![cfg(unix)]` shrinks it to `< 995` lines.
- **Keep pre-existing multi-file binaries intact**: `cargo nextest run -p noko-ai-agents --tests` must still run `integration`, `agent_inproc`, `cli_and_usage`, and `codex_driver`.
- **Dry-run smoke script only**: Validate `pi-live-smoke.sh` with `sh -n` and `NOKO_LIVE_DRY_RUN=1` (never invoke live APIs).

## Task Breakdown and Status

| Task | Description | Status |
| --- | --- | --- |
| T1 | Move 35 `tests/*.rs` files and 2 companion directories (`acp_external/`, `pi_rpc/`) into `tests/integration/` while preserving `agent_inproc/`, `cli_and_usage/`, `codex_driver/`, `live-launchers/`, and `*-live-smoke.sh` | NOT_STARTED |
| T2 | Create `tests/integration/main.rs` with `#![forbid(unsafe_code)]` and all 35 `mod` declarations (6 with `#[cfg(unix)]`), removing `#![cfg(unix)]` from child files and keeping `acp_external.rs` strictly `< 1,000` lines | NOT_STARTED |
| T3 | Update `crates/ai-agents/noko-ai-agents/tests/pi-live-smoke.sh:103` to `--test integration -E 'test(/^pi_live::/)'` (leave `README.md` untouched unless owner authorization is supplied) | NOT_STARTED |
| T4 | Run scoped clippy, nextest, offline `--list` verification for all 5 `models_<provider>` selectors, fmt, shell syntax/dry-run, layout, and line-count verification; update Progress Log | NOT_STARTED |

## Verification Commands and Expected Evidence

Run in foreground with:
```bash
export TMPDIR="$HOME/.noko-tmp" CARGO_TERM_QUIET=true CARGO_BUILD_JOBS=4 NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1
```

1. **Layout & line counts**:
   - `find crates/ai-agents/noko-ai-agents/tests -maxdepth 1 -name '*.rs'` -> empty output.
   - `wc -l crates/ai-agents/noko-ai-agents/tests/integration/main.rs crates/ai-agents/noko-ai-agents/tests/integration/*.rs` -> every file `< 1000` lines (specifically `acp_external.rs < 1000`).
2. **Smoke script syntax, dry-run & offline `models_<provider>` selector verification (zero live API calls)**:
   - `sh -n crates/ai-agents/noko-ai-agents/tests/pi-live-smoke.sh && NOKO_LIVE_DRY_RUN=1 sh crates/ai-agents/noko-ai-agents/tests/pi-live-smoke.sh` -> exit 0, prints `PASS_COUNT=1`.
   - `for provider in openrouter openai anthropic gemini cursor; do mise exec -- cargo test --locked --offline -p noko-ai-agents --test integration -- --ignored --exact "models_${provider}::live_${provider}_model_listing" --list || exit; done` -> exit 0; each iteration lists exactly `models_<provider>::live_<provider>_model_listing: test`.
   - Post-authorization only (not part of active worker diff until owner authorizes `README.md:322-340`): `rg -n -- 'models_(openrouter|openai|anthropic|gemini|cursor)|--ignored --exact live_(openrouter|openai|anthropic|gemini|cursor)_model_listing' README.md` confirms only the 5 updated `models_<provider>::live_<provider>_model_listing` selectors under `--test integration` remain.
3. **Lint**:
   - `mise exec -- cargo clippy -p noko-ai-agents --tests -- -D warnings` -> exit 0, zero warnings.
4. **Tests**:
   - `mise exec -- cargo nextest run -p noko-ai-agents --tests` -> exit 0; runs `integration`, `agent_inproc`, `cli_and_usage`, and `codex_driver`.
5. **Formatting**:
   - `mise exec -- cargo fmt -p noko-ai-agents -- --check` -> exit 0.

## Completion Criteria

- [ ] Zero top-level `.rs` files remain in `crates/ai-agents/noko-ai-agents/tests/`
- [ ] Pre-existing multi-file binaries (`agent_inproc`, `cli_and_usage`, `codex_driver`) and `live-launchers/` remain untouched
- [ ] `pi-live-smoke.sh:103` targets `--test integration -E 'test(/^pi_live::/)'` and passes syntax + dry-run
- [ ] All 5 `models_<provider>::live_<provider>_model_listing` ignored tests pass offline `--list` verification under `--test integration` with `README.md` left untouched unless owner authorization is explicitly granted for lines 322-340
- [ ] `#![forbid(unsafe_code)]` is at `tests/integration/main.rs` and every touched `.rs` file is `< 1,000` lines
- [ ] Scoped clippy, nextest, and fmt checks pass with exit 0
- [ ] Progress Log updated

## Progress Log

### Session: 2026-12-13
**Tasks Completed**: Plan created
**Blockers**: None
**Notes**: Independent Wave 1 plan.
