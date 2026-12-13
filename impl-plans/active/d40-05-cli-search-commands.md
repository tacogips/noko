# Implementation Plan: D40-05 CLI Search Management Commands (`noko search index|reindex|status`)

- **Plan ID**: `d40-05-cli-search-commands`
- **Status**: `In Progress`
- **Wave**: `3`
- **Depends On**: `["d40-03-surface-catalog-search", "d40-04-search-engine-tantivy"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-13`
- **Design References**:
  - `design-docs/specs/design-search-tantivy.md` (§4.4, §5, §7)
  - `design-docs/specs/command.md` (§4.0)
  - `design-docs/specs/decisions.md` (`D40`)
- **Write Paths**:
  - `src/composition/stores.rs`
  - `src/commands/search.rs`
  - `src/cli/positional_help.rs`
  - `skills/noko-search/SKILL.md`
  - `tests/cli_search.rs`
- **Shared Paths**: `[]`

## 1. Intent & Repository Context

The `noko` CLI currently supports only `noko search <query> ...` (`src/commands/search.rs`), which synchronizes tasks and knowledge and prints ranked hits. Under `D40`, `noko search` must also expose:
- `noko search index [--output text|json]`
- `noko search reindex [--allow-omitted-sources] [--output text|json]`
- `noko search status [--output text|json]`

Management commands cover `LocalOwner` stores (`tasks`, `knowledge`, and `<app_root>/memory` without creating absent never-enrolled memory dirs and without scanning owner-isolated host roots), while ordinary `noko search <query>` stays independent of local memory-store health.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify `crates/services/noko-search`, `crates/core/noko-memory`, or `crates/core/noko-surface` (owned by Waves 1–2).
- Do NOT scan `<app_root>/.noko/host-state/owners/*` or add `--memory-root` / path-override flags (prohibited by D39/D40).
- Do NOT break existing `noko search <query>` JSON schema (`{"results": [{"doc_key", "rank", "snippet", "title"}]}`) or `noko knowledge search`.
- Do NOT use forbidden words (`gateway`, `riela`, `addon`, `kaiba`, `monja`) in `skills/noko-search/SKILL.md` or CLI help text (enforced by `tests/cli_skill_option.rs` and `noko-archtest`).
- Keep every touched Rust file strictly under `1000` lines with `#![forbid(unsafe_code)]`.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `src/commands/research.rs:parse` (subcommand vs default query dispatch), `src/commands/search.rs:265-280` (sorted-key JSON vs concise text output), `src/commands/maintenance/memory.rs:68-72` (`ctx.app_root.join("memory")`), `tests/cli_search.rs`.

### 3.1 `src/composition/stores.rs`
- Add `pub memory: PathBuf` (`app_root.join("memory")`) to `StorePaths` — do **NOT** create `self.memory` inside `StorePaths::ensure_dirs()` so a fresh `<app_root>` stays free of an unused `memory/` directory!
- Keep `sync_index(index, tasks, knowledge)` syncing ONLY `tasks` and `knowledge` (`index.index_from_stores(tasks, knowledge, &[]).map(|_| ())`) so `noko search <query>` and `noko knowledge search` never fail on unreadable local memory.
- Add helpers:
```rust
pub fn local_memory_root(composition: &Composition) -> PathBuf;
pub fn index_local_stores(
    index: &mut noko_search::SearchIndex,
    tasks: &dyn TaskStore,
    knowledge: &dyn noko_knowledge::KnowledgeStore,
    memory: &noko_memory::store::MemoryStore<'_>,
) -> noko_search::Result<noko_search::IndexReport>;
pub fn reindex_local_stores(
    composition: &Composition,
    tasks: &dyn TaskStore,
    knowledge: &dyn noko_knowledge::KnowledgeStore,
    memory: &noko_memory::store::MemoryStore<'_>,
    options: noko_search::ReindexOptions,
) -> Result<noko_search::IndexReport, Box<dyn std::error::Error>>;
pub fn inspect_search_status(
    composition: &Composition,
) -> noko_search::Result<noko_search::SearchStatus>;
```
- `reindex_local_stores` MUST call `noko_search::SearchIndex::reindex_stores_at(&paths.app_root, tasks, knowledge, &[memory], options)` directly WITHOUT calling `open_search` first (preserving any populated healthy legacy v3 flat index across pre-cutover interruption).
- `inspect_search_status` MUST call `noko_search::SearchIndex::inspect_status(&composition.app_root)` WITHOUT calling `paths.ensure_dirs()`, `open_tasks`, `open_knowledge`, or `open_search` (strictly read-only).

### 3.2 `src/commands/search.rs`
- Dispatch in `parse(_top: TopLevel, argv: &[String]) -> Parsed`:
  - Inspect `argv.first().map(String::as_str)`:
    - `"index"` -> management action `Index { json }` (accepts ONLY `--output text|json`; any other flag or positional exits `2` via `UsageError`).
    - `"reindex"` -> management action `Reindex { allow_omitted_sources, json }` (accepts ONLY `--allow-omitted-sources` and `--output text|json`; any other flag or positional exits `2`).
    - `"status"` -> management action `Status { json }` (accepts ONLY `--output text|json`; any other flag or positional exits `2`).
    - Otherwise (including `argv[0] == "--"` followed by `"index"` / `"reindex"` / `"status"` / `"-flag"`) -> existing `Query` parser unchanged!
- Update `help(_top: TopLevel) -> &'static str` to list all four usage forms cleanly (`noko search <query> ...`, `noko search index ...`, `noko search reindex ...`, `noko search status ...`).
- Execution formatting:
  - `Index` / `Reindex`: construct `MemoryStore::new(&stores::local_memory_root(ctx), &clock)` (using `noko_clock::SystemClock` / `ctx.clock()`), execute `index_local_stores` or `reindex_local_stores`, redact error messages on failure (`ExitStatus::Failure`), and emit either sorted-key JSON (`serde_json::to_value(&report)` with `sort_all_objects()`) or human-readable key-value text summary.
  - `Status`: call `stores::inspect_search_status(ctx)` strictly read-only and emit sorted-key JSON or human-readable text summary.

### 3.3 `src/cli/positional_help.rs`
- Add operand help entries:
  - `"noko search index" => "[--output text|json]"`
  - `"noko search reindex" => "[--allow-omitted-sources] [--output text|json]"`
  - `"noko search status" => "[--output text|json]"`

### 3.4 `skills/noko-search/SKILL.md`
- Update usage block and examples to document `noko search index`, `noko search reindex [--allow-omitted-sources]`, `noko search status`, and `--` escaping for literal queries starting with `index`, `reindex`, `status`, or `-`.
- Preserve exact two-line YAML frontmatter (`name: noko-search`, `description: ...`) and zero forbidden words.

### 3.5 `tests/cli_search.rs`
- Retain all existing tests and add CLI tests covering `search_index_*`, `search_reindex_*`, `search_status_*`, and `search_query_*`.

## 4. Key Pitfalls & What Not To Do

- **`noko search status` read-only invariant**: On a fresh `HOME` with no `.noko/nokoapp/search-index`, `noko search status --output json` MUST exit `0`, report `"initialized": false`, and leave `.noko/nokoapp/search-index` AND `.noko/nokoapp/memory` absent on disk!
- **`--` literal query escape**: `noko search -- index --output json` vs `noko search --output json -- index` — notice in existing `parse`, `--output json` can appear BEFORE `--`! Be careful: ONLY treat `"index" | "reindex" | "status"` as a management subcommand when `argv.first()` is literally `"index" | "reindex" | "status"` (i.e., before `--` and before flags). That way `noko search -- index` and `noko search --output json -- status` both parse cleanly as literal queries!
- **Fresh root without `memory/`**: `noko search index` and `noko search reindex` MUST succeed when `<app_root>/memory` does not exist and MUST NOT create `<app_root>/memory`.
- **Ordinary query independence**: `noko search --scope tasks quartzneedle` MUST still return task hits even if `<app_root>/memory/corrupt.sqlite` contains unreadable/corrupt bytes.
- **No forbidden words in `skills/noko-search/SKILL.md`**: Never write `gateway`, `riela`, `addon`, `kaiba`, or `monja`.

## 5. Test Cases

- `search_status_read_only_on_fresh_root` -> exits `0`, JSON has `initialized: false, document_count: 0`, and creates neither `search-index/` nor `memory/`.
- `search_index_fresh_and_incremental_and_recovery` -> on fresh root without `memory/`, succeeds without creating `memory/`, reports `rebuilt: true, rebuild_reason: "initialized"` and indexed task/note counts; second run reports `rebuilt: false, rebuild_reason: null`; after corrupting active `meta.json`, `noko search index --output json` reports `rebuilt: true, rebuild_reason: "recovered"`.
- `search_index_and_reindex_cover_local_memory` -> after saving a memory entry via `noko memory save` (or `MemoryStore::save` under `.noko/nokoapp/memory`), `noko search index` and `noko search reindex` include the memory source in `applied_sequences`, `noko search status` reports `documents_by_kind["memory"] >= 1`, and `noko search reindex` reports `rebuilt: true, rebuild_reason: "explicit_reindex"` with incremented `generation`.
- `search_reindex_unverified_enrollment_requires_flag` -> after corrupting `sync.sqlite` so `noko search status` reports `enrollment_unverified: true`, default `noko search reindex` exits `1` leaving `enrollment_unverified: true`; `noko search reindex --allow-omitted-sources` exits `0` and clears `enrollment_unverified: false`.
- `search_query_independent_of_unreadable_memory` -> placing a corrupt/unreadable file in `.noko/nokoapp/memory/bad.sqlite` still lets `noko search quartzneedle --scope tasks --output json` succeed with expected task hit.
- `search_double_dash_escapes_subcommand_words` -> `noko search -- index --output json` / `noko search --output json -- status` execute as queries (not management subcommands), while `noko search index extra` and `noko search status --allow-omitted-sources` exit `2`.
- `search_subcommands_help_and_skill` -> `noko search index --help`, `noko search reindex --help`, `noko search status --help`, and `noko search index --skill` exit `0`.

## 6. Verification Commands

Run in the foreground with `CARGO_TERM_QUIET=true` and `mise exec --`:

1. `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko --test cli_search` -> all search CLI tests pass, exit `0`.
2. `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko --test cli_inventory --test cli_skill_option` -> inventory and skill tests pass, exit `0`.
3. `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko --lib -E 'test(missing_operand_errors_have_specific_help)'` -> positional help test passes, exit `0`.
4. `CARGO_TERM_QUIET=true mise exec -- cargo clippy -p noko --all-targets -- -D warnings` -> exit `0`.
5. `mise exec -- cargo fmt -p noko -- --check` -> exit `0`.

## 7. Completion Criteria

- [x] `noko search index`, `noko search reindex [--allow-omitted-sources]`, and `noko search status` implemented in `src/commands/search.rs` and `src/composition/stores.rs`.
- [x] `src/cli/positional_help.rs` and `skills/noko-search/SKILL.md` updated cleanly.
- [x] `tests/cli_search.rs`, `tests/cli_inventory.rs`, `tests/cli_skill_option.rs`, positional help unit test, clippy, and fmt pass.

## Progress Log

- 2026-12-13: Plan authored from accepted design `design-docs/specs/design-search-tantivy.md` (D40).
- 2026-12-13: Implemented lifecycle CLI dispatch, local store composition, help, skill guidance, and focused CLI regressions. Verification is in progress; formal review and finalization follow in later workflow steps. The existing parser treats all words after `--` as literal query text, so output options precede `--`.
- 2026-12-13: Final-source verification passed: CLI search 15/15, inventory and skill 12/12, positional help 1/1, clippy and fmt. Logs are in `tmp/d40-tantivy-only-search/d40-05-cli-search-commands/`; review and finalization remain downstream.
- 2026-12-13: Integration review finding INT-D40-05-01 resolved by the architect after the workflow ended blocked (checkpoint amendment budget exhausted): regenerated `testdata/contracts/cli-help-tree.txt` with `NOKO_BLESS_CONTRACTS=1`; `cli_help_tree_contract` now passes. Final integration review of the combined D40 tree by the workflow did not complete; plans stay in `impl-plans/active` until the owner accepts the branch.
