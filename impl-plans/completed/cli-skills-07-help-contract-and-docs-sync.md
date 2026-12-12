# Implementation Plan: CLI-SKILLS-07 CLI Help Contract Snapshots and Command Reference Sync

- **Plan ID**: `cli-skills-07-help-contract-and-docs-sync`
- **Status**: `Completed`
- **Wave**: `3`
- **Depends On**:
  - `cli-skills-05-embed-and-cli-dispatch`
- **Design References**:
  - `design-docs/specs/design-cli-skills.md` (§6.1, §6.3, §7.3)
- **Write Paths**:
  - `testdata/contracts/cli-help-tree.txt`
  - `testdata/contracts/gaps.toml`
  - `docs/commands/noko.md`
  - `target/cli-skills-build/cli-skills-07-help-contract-and-docs-sync`
  - `target/IMPL-07/tmp/sandboxrun`
- **Shared Paths**: `[]`
- **Artifact Roots**:
  - `target/cli-skills-build/cli-skills-07-help-contract-and-docs-sync`
  - `target/IMPL-07/tmp/sandboxrun`

## 1. Intent & Repository Context

Synchronize the committed CLI help contract snapshot (`testdata/contracts/cli-help-tree.txt`), gap ledger (`testdata/contracts/gaps.toml` if required by live post-`D39` tree), and generated command reference (`docs/commands/noko.md`) with live `--help` output after Wave 2 adds `--skill` to `src/cli/help.rs` (and reconcile the pre-`D39` baseline snapshot from commit `8630375` which predates `TopLevel::Config`). Verify all existing CLI contract/docs-drift/help/inventory/superseded/routine tests and `noko-archtest` pass cleanly. Runs in parallel in Wave 3 alongside `cli-skills-06-skill-integration-tests`.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify `src/`, `crates/`, `skills/`, `tests/`, `.gitleaks.toml`, or `testdata/audit/signoff.toml`.
- Do NOT introduce any entries into `[help_failures]` in `testdata/contracts/gaps.toml` (`tests/contract_surface/cli.rs:203` requires `[help_failures]` to remain empty).
- Do NOT introduce prohibited wording (`gateway`, `riela`, `addon`, `kaiba`, `monja`) or emojis into `docs/commands/noko.md` or `testdata/contracts/cli-help-tree.txt` (enforced by `noko-archtest` `policy/wording.rs`).

## 3. Target Files & Exact Refresh Procedure

Patterns to imitate: `tests/contract_surface/cli.rs:cli_help_tree_contract` (`NOKO_BLESS_CONTRACTS=1`) and `tests/cli_docs_drift.rs:command_reference_matches_live_help`.

1. `testdata/contracts/cli-help-tree.txt`:
   - Refresh via `NOKO_BLESS_CONTRACTS=1` running `cli_help_tree_contract` in `tests/contract_surface.rs` against the freshly built Wave 2 `noko` binary (captures updated `noko --help` documenting `--skill`, plus post-`D39` `noko config*` and updated help hashes).
2. `testdata/contracts/gaps.toml`:
   - If `cli_help_tree_contract` reports stale `missing_catalog_paths` or `uncatalogued_live_leaves` after blessing `cli-help-tree.txt`, update ONLY those arrays to match the live tree while keeping `[help_failures]` empty and `manifest_expected` untouched.
3. `docs/commands/noko.md`:
   - Regenerate from live `noko <path> --help` for every path listed before `[leaves]` in `testdata/contracts/cli-help-tree.txt` using the exact rendering rule in `tests/cli_docs_drift.rs:29-48` (`# noko command reference\n\n`, `## {path}\n\n```text\n{help}```\n\n`, replacing `CARGO_PKG_VERSION` with `<VERSION>` and temp `HOME` with `<HOME>`).
   - Confirm `docs/commands/noko.md` documents `--skill` under `## noko`, lists `config` and `## noko config*`, and passes `noko-archtest` wording checks.

## 4. Key Pitfalls & What Not To Do

- `tests/contract_surface/cli.rs::sandbox_run_unavailable_backend_fails_closed` writes a temporary directory under `target/IMPL-07/tmp/sandboxrun` — this directory is explicitly declared in `writePaths` and `artifactRoots` so running `--test contract_surface` never triggers an untracked-path error.
- Always run `cli_help_tree_contract` a second time **WITHOUT** `NOKO_BLESS_CONTRACTS=1` to verify the committed `testdata/contracts/cli-help-tree.txt` matches live output cleanly.
- Never manually hand-edit SHA-256 hashes in `testdata/contracts/cli-help-tree.txt`; always generate them from the live binary via `NOKO_BLESS_CONTRACTS=1`.

## 5. Verification Commands & Expected Evidence

```sh
mkdir -p "$HOME/.noko-tmp"
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" \
  CARGO_TARGET_DIR="$PWD/target/cli-skills-build/cli-skills-07-help-contract-and-docs-sync" \
  CARGO_BUILD_BUILD_DIR="$PWD/target/cli-skills-build/cli-skills-07-help-contract-and-docs-sync/build" \
  NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 \
  mise exec -- cargo nextest run -p noko --test cli_help --test cli_inventory --test cli_superseded --test cli_routine --test contract_surface --test cli_docs_drift
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" \
  CARGO_TARGET_DIR="$PWD/target/cli-skills-build/cli-skills-07-help-contract-and-docs-sync" \
  CARGO_BUILD_BUILD_DIR="$PWD/target/cli-skills-build/cli-skills-07-help-contract-and-docs-sync/build" \
  NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 \
  mise exec -- cargo nextest run --locked --offline -p noko-archtest
```

Expected: both commands exit `0` (without `NOKO_BLESS_CONTRACTS`), confirming `cli_help`, `cli_inventory`, `cli_superseded`, `cli_routine`, `contract_surface`, `cli_docs_drift`, and all `noko-archtest` boundary/wording rules pass.

## 6. Completion Criteria

- [x] `testdata/contracts/cli-help-tree.txt` refreshed and matches live `--help` without `NOKO_BLESS_CONTRACTS`.
- [x] `testdata/contracts/gaps.toml` synchronized (if needed) with `[help_failures]` empty.
- [x] `docs/commands/noko.md` matches live `--help` (`tests/cli_docs_drift.rs` passes) and passes `noko-archtest` wording checks.
- [x] All 6 CLI contract test binaries and `noko-archtest` pass with exit `0`.

## 7. Progress Log

- Plan created: 2026-12-13 (Status: `Ready`).

- 2026-12-13: Refreshed the help tree with the scoped `cli_help_tree_contract` blessing (1 passed), regenerated 329 reference sections from live help, and confirmed the existing gap ledger remains valid with empty `[help_failures]`. Unblessed six-binary nextest: 49 passed; offline `noko-archtest`: 45 passed. Formal review and final integration remain pending.
