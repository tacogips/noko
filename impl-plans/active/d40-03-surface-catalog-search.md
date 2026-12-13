# Implementation Plan: D40-03 Surface Catalog Registration for Search Management Commands (`noko-surface`)

- **Plan ID**: `d40-03-surface-catalog-search`
- **Status**: `In Progress`
- **Wave**: `1`
- **Depends On**: `[]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-13`
- **Design References**:
  - `design-docs/specs/design-search-tantivy.md` (§5.1)
  - `design-docs/specs/command.md` (§4.0)
  - `design-docs/specs/decisions.md` (`D40`)
- **Write Paths**:
  - `crates/core/noko-surface/src/catalog_rows.rs`
  - `crates/core/noko-surface/tests/d25_inventory.rs`
- **Shared Paths**: `[]`

## 1. Intent & Repository Context

`crates/core/noko-surface/src/catalog_rows.rs` is the authoritative CLI inventory consumed by `src/cli/inventory.rs`, `--help`, `--skill` nested command recognition (`src/cli/mod.rs:is_standalone_skill_request`), and `tests/cli_inventory.rs`. Today only `search.invoke` (`noko search`) is registered. Under `D40`, `noko search index`, `noko search reindex`, and `noko search status` must be registered with their exact options.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify `src/cli/`, `src/commands/`, or `skills/noko-search/SKILL.md` in this plan (owned by Wave 3 `d40-05-cli-search-commands`).
- Do NOT alter any existing non-`search` catalog row or add dependencies to `noko-surface` (`noko-surface` must maintain an empty normal dependency closure per `noko-archtest`).
- Keep every touched Rust file strictly under `1000` lines with `#![forbid(unsafe_code)]`.

## 3. Target Files, Exact Symbols & Signatures

Pattern to imitate: `crates/core/noko-surface/src/catalog_rows.rs:401` (`search.invoke`) and `crates/core/noko-surface/tests/d25_inventory.rs:270-296` (`extension_rows_present`).

### 3.1 `crates/core/noko-surface/src/catalog_rows.rs`
- Immediately after `search.invoke` (`noko search`), add three `Operation` rows in family `"search"` with `SurfaceKind::Cli => Availability::Implemented` and `GraphQl | WebApi | Library => Availability::Excluded { reason: "No binding for this surface" }`:
  - `id: "search.index"`, `summary: "search index"`, `Binding::Cli { path: "noko search index", options: &["--output"] }`
  - `id: "search.reindex"`, `summary: "search reindex"`, `Binding::Cli { path: "noko search reindex", options: &["--allow-omitted-sources", "--output"] }`
  - `id: "search.status"`, `summary: "search status"`, `Binding::Cli { path: "noko search status", options: &["--output"] }`

### 3.2 `crates/core/noko-surface/tests/d25_inventory.rs`
- Extend `extension_rows_present` with the three new rows and their exact options:
  - `("search index", &["--output"])`
  - `("search reindex", &["--allow-omitted-sources", "--output"])`
  - `("search status", &["--output"])`

## 4. Key Pitfalls & What Not To Do

- Ensure all `Operation.id` values are unique and every row specifies all four `SurfaceKind` variants (`Cli`, `GraphQl`, `WebApi`, `Library`) so `invariant_violations(catalog())` stays empty.
- Do NOT add `--remote`, `--bot`, or any D39-retired option (`--session-store`, `--artifact-root`, etc.).
- Keep `catalog_rows.rs` well under `1000` lines (currently ~402 lines).

## 5. Test Cases

- `extension_rows_present` -> confirms `noko search`, `noko search index`, `noko search reindex`, and `noko search status` exist as `Implemented` CLI operations with exact expected option slices.
- `check_surface_has_no_violations` and `catalog_is_valid_and_stable` -> zero invariant violations.
- `extension_rows_have_no_remote_or_bot` and `d39_retired_options_are_absent_from_every_cli_binding` -> pass unchanged.

## 6. Verification Commands

Run in the foreground with `CARGO_TERM_QUIET=true` and `mise exec --`:

1. `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-surface` -> all tests pass, exit `0`.
2. `CARGO_TERM_QUIET=true mise exec -- cargo clippy -p noko-surface --all-targets -- -D warnings` -> exit `0`.
3. `mise exec -- cargo fmt -p noko-surface -- --check` -> exit `0`.

## 7. Completion Criteria

- [x] `search.index`, `search.reindex`, and `search.status` registered in `catalog_rows.rs`.
- [x] `d25_inventory.rs` verifies the new rows and exact option sets.
- [x] `noko-surface` nextest, clippy, and fmt pass.

## Progress Log

- 2026-12-13: Plan authored from accepted design `design-docs/specs/design-search-tantivy.md` (D40).

- 2026-12-13: Registered the three search management catalog rows and exact-option inventory checks. All 24 noko-surface tests, crate Clippy, and crate formatting checks passed. Formal review and workflow finalization remain pending.
