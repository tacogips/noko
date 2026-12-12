# Implementation Plan: D39-04 Surface Catalog Inventory Update (`noko-surface`)

- **Plan ID**: `d39-04-surface-inventory`
- **Status**: `In Progress`
- **Wave**: `1`
- **Depends On**: `[]`
- **Design References**:
  - `design-docs/specs/design-config-db-workflows.md` (§3, §5.1, §5.3, §6.1, §6.2)
  - `design-docs/specs/command.md` (§2, §4.1, §4.2, §4.18)
  - `design-docs/specs/decisions.md` (`D39`)
- **Write Paths**:
  - `crates/core/noko-surface/src/catalog_rows.rs`
  - `crates/core/noko-surface/tests/d25_inventory.rs`
  - `crates/core/noko-surface/tests/parity.rs`
- **Shared Paths**: `[]`

## 1. Intent & Repository Context

Update the authoritative CLI operation inventory in `noko-surface` so it reflects D39: register the new `config.{path,show,init,validate,set}`, `workflow.{show,import,export}`, and `package.sync` operations, and remove all retired path-override CLI options (`--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--event-root`, `--runtime-environment-file`, `--from-registry`, `--mutable`, `--exclude-mutable`) from all operation bindings and parity tests.

## 2. Non-Goals & Forbidden Changes

- Do NOT edit `src/cli/` or `src/commands/` here (those belong to Wave 2 & Wave 3).
- Do NOT remove unrelated operation families or change non-D39 flags.
- Keep `catalog_rows.rs` strictly under `1000` lines (split into a helper module if needed, though removing flags and adding 9 concise rows will stay well under `1000` lines).

## 3. Target Files, Exact Symbols & Signatures

Pattern to imitate: `crates/core/noko-surface/src/catalog_rows.rs` (`Operation { id, family, summary, bindings, availability }`).

1. `crates/core/noko-surface/src/catalog_rows.rs`:
   - Add operations for family `"config"`:
     - `config.path` (`noko config path`, options `&["--output"]`)
     - `config.show` (`noko config show`, options `&["--effective", "--output"]`)
     - `config.init` (`noko config init`, options `&["--force", "--output"]`)
     - `config.validate` (`noko config validate`, options `&["--output"]`)
     - `config.set` (`noko config set`, options `&["--output"]`)
   - Add / update `"workflow"` operations:
     - `workflow.show` (`noko workflow show`, options `&["--compact", "--scope", "--output"]`)
     - `workflow.import` (`noko workflow import`, options `&["--overwrite", "--output"]`)
     - `workflow.export` (`noko workflow export`, options `&["--file", "--dir", "--compact", "--scope", "--output"]`)
     - Update `workflow.list` (`--source`, `--package`, `--scope`, `--activation`, `--description`, `--output`; remove `--exclude-mutable`), `workflow.register` (`--id`, `--overwrite`, `--output`; remove `--mutable`), `workflow.validate` (add `--file`, remove `--workflow-definition-dir`), `workflow.update` (add `--expected-revision`).
   - Add `"package"` operation:
     - `package.sync` (`noko package sync`, options `&["--scope", "--output"]`).
   - Strip `--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--event-root`, `--runtime-environment-file`, and `--from-registry` from every `Binding::Cli { options, .. }` across `run`, `rrun`, `node`, `call-step`, `workflow-call`, `events`, `serve`, `session`, `loop`, `task`, `gc`, `storage`, `graphql`, `instance`, `routine`, `workflow`, and `package` rows.
2. `crates/core/noko-surface/tests/{d25_inventory.rs,parity.rs}`:
   - Remove assertions expecting the retired path flags.
   - Add assertions verifying: (a) ZERO operations in `catalog()` declare `--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--event-root`, `--runtime-environment-file`, or `--from-registry`; and (b) `config.{path,show,init,validate,set}`, `workflow.{show,import,export}`, and `package.sync` are present and `Implemented` on `SurfaceKind::Cli`.

## 4. Key Pitfalls & What Not To Do

- Note that `package init <dir>` keeps its non-runtime scaffolding flag `--workflow-definition-dir`? NO — check `design-config-db-workflows.md` §6.2: `--workflow-definition-dir` is removed across ALL commands including `package init|run|temp-run`! Remove it from every `Binding::Cli` row without exception.
- Keep `workflow.definition` actions aligned with D39 (remove `--session-store` and `--workflow-definition-dir`, retain history/definition actions).

## 5. Test Cases

- `catalog()` contains all 5 `config.*` ops, `workflow.{show,import,export}`, and `package.sync`.
- Iterating every `Operation` and every `Binding::Cli` confirms zero occurrences of `--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--event-root`, `--runtime-environment-file`, `--from-registry`, `--mutable`, `--exclude-mutable`.

## 6. Verification Commands

- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-surface` — all tests pass, exit `0`.
- `CARGO_TERM_QUIET=true mise exec -- cargo clippy -p noko-surface --all-targets -- -D warnings` — exit `0`.
- `mise exec -- cargo fmt -p noko-surface -- --check` — exit `0`.

## 7. Completion Criteria

- [x] `catalog_rows.rs` updated with new D39 commands and zero retired path flags.
- [x] `d25_inventory.rs` and `parity.rs` updated with positive and negative D39 assertions.
- [x] `cargo nextest run -p noko-surface`, clippy, and fmt pass.

## Progress Log

- 2026-12-12: Added D39 CLI catalog entries and removed eight retired options; added positive and global negative inventory assertions. Shared-tree nextest passed 24 tests; clippy and fmt passed. Independent review and finalization remain downstream.
