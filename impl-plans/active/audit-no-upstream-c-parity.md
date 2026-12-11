# ANU-C: noko-parity on the Frozen Inventory

**Plan ID**: ANU-C
**Status**: Ready
**Wave**: 3 (depends on: ANU-A, ANU-B; it needs the real `testdata/audit/frozen-inventory.toml`)
**Design Reference**: design-docs/specs/design-verification-cutover.md, section 5.3.2 (`noko-parity` bullet) and 5.3.1 (flags)
**Shared Contract**: impl-plans/active/audit-no-upstream-shared-contract.md (binding)

## Intent and context

`noko-parity` reconstructs its required IDs through `noko_audit::PinnedTrees` and reads `RielaAddons.swift` from the pinned riela tree. It also resolves `testdata/audit/trees.json` in the baseline `observed()`. Switch all of this to the frozen inventory, and drop `--vemna-root`. Failing tests to fix: `coverage_negative::checked_in_inventory_covers_independent_required_ids`, `coverage_negative::checked_in_ledgers_report_invalid_exits_and_pending_baseline_validation` and `coverage_filters::area_selection_scopes_overlay_errors_and_counts_all_rows`.

## Non-goals

- Do not edit the noko-audit crate, `testdata/**`, `mise.toml` or the parity record/run/compare logic.
- Keep the riela binary `source_rev` probe (`git -C ../riela rev-parse HEAD` in `cli.rs:observed`) unchanged. Per design DD-6 it is runtime-binary provenance.

## Tasks

1. `crates/tooling/noko-parity/src/inventory/mod.rs` `required_ids`: the new signature is `pub fn required_ids(root: &Path) -> Result<BTreeSet<String>, ParityError>`.
   - Load `noko_audit::load_frozen_inventory(&root.join("testdata/audit"))`.
   - The ids are `upstream::frozen_in_scope(root, &frozen)`, plus the unchanged `upstream::runtime_ids(...)` and `noko::extract(root)`.
   - Call `riela_addons::reconcile_d20(&frozen.addons, &data_rs)` unchanged, then add `addon:{name}` for each frozen addon.
   - Map `AuditError` to `ParityError::Invalid`, the same way the current code does.
2. `crates/tooling/noko-parity/src/inventory/upstream.rs`:
   - Delete `extract` and `extract_from_trees`.
   - Add `pub(crate) fn frozen_in_scope(root: &Path, frozen: &noko_audit::FrozenInventory) -> Result<Vec<String>, ParityError>`. It applies the existing `in_scope` filter to `noko_audit::extract_required_ids(root, frozen)`, which is `ids ∪ surface_cli ∪ live`, the same audit set parity consumed before (design 5.3.2 and DD-11). Do not filter only `frozen.ids`, because that would drop documented CLI IDs from the parity requirements.
   - Keep `in_scope` and `runtime_ids` unchanged.
   - Update the module doc so it no longer says "Audit source extraction".
3. `crates/tooling/noko-parity/src/cli.rs` (986 lines; keep the net change negative):
   - `observed(base)`: drop the `vemna_root` parameter. The riela `inventory` value becomes `frozen.riela_revision`, read via `load_frozen_inventory(Path::new("testdata/audit"))`, or an empty string on error. This keeps the current failure semantics, where mismatch reporting happens in `verify_baseline`.
   - `verify_baseline(base)` and `required()` drop `vemna_root` and `path`.
   - In the arg parsing near lines 688-722, remove `--vemna-root` from `baseline verify`, `inventory emit` and `coverage`, including from the `validate_args` lists, the usage strings and the top-level usage line at about line 769.
4. `crates/tooling/noko-parity/src/cli/coverage_cmd.rs`: remove the `vemna_root` parameter and thread the new `required()`/`observed()` signatures through.
5. `crates/tooling/noko-parity/src/bin/emit-inventory.rs`: the usage becomes `emit-inventory ROOT features|plugins`. It calls `required_ids(&root)`.
6. `crates/tooling/noko-parity/tests/coverage_negative.rs`: in both failing tests, call `required_ids(&root)`. Remove `trees.json`, `../vemna` and `PATH` usage. Keep every assertion.
7. `crates/tooling/noko-parity/tests/coverage_filters.rs`:
   - Remove the `trees.json` read and the `vemna/tmp/upstream/riela-53f3a229` symlink.
   - Where the fixture needs the riela revision, take it from `load_frozen_inventory(source/testdata/audit).riela_revision`.
   - If the coverage command still needs a `riela` path for `../riela` source_rev probing, create an empty temp directory or a `git init` temp repo in the isolated home instead of a symlink to an upstream tree, and adjust the expected `source_rev` accordingly. Keep the area-selection assertions unchanged.
   - The test already symlinks `testdata/audit`, so the frozen file is visible.
8. `crates/tooling/noko-parity/README.md`: remove the `<VEMNA_ROOT>`/`--vemna-root` paragraphs. Document that required IDs come from `testdata/audit/frozen-inventory.toml` (D-AUDIT-NO-UPSTREAM) and the new `emit-inventory ROOT features|plugins` usage.

## Pitfalls

- Do not keep a silent fallback that still reads `trees.json`.
- `cli.rs` must stay under 1,000 lines. Check with `wc -l`.
- The numeric `cli:` false-positive filter in `in_scope` must stay. Frozen ids may contain such entries.
- `riela_addons::reconcile_d20` takes `&BTreeSet<String>` (`riela_addons.rs:86`), but `frozen.addons` is a `Vec<String>`. Collect it into a `BTreeSet` before the call.
- `reconcile_d20` must still run. Do not skip it when `addons` is non-empty.

## Test cases

- `checked_in_inventory_covers_independent_required_ids` -> passes with no `../vemna`.
- `checked_in_ledgers_report_invalid_exits_and_pending_baseline_validation` -> passes, with the same differences/baseline assertions.
- `area_selection_scopes_overlay_errors_and_counts_all_rows` -> passes without any upstream symlink.
- Running the `coverage --vemna-root x` CLI -> usage error (add an assertion to an existing CLI test in `coverage_filters.rs` or `coverage_negative.rs`).

## Verification (logs in target/CUTOVER-FIX/run3/ANU-C-*.log with EXIT_STATUS)

1. `<prefix> cargo nextest run --profile low-mem -p noko-parity --test coverage_negative --test coverage_filters` -> pass.
2. `<prefix> cargo nextest run --profile low-mem -p noko-parity` -> pass. The crate-wide run is justified because a public function signature changed.
3. `<prefix> cargo clippy --locked -p noko-parity --all-targets -- -D warnings` -> exit 0.
4. `mise exec -- cargo fmt -p noko-parity --check` -> exit 0.
5. `git grep -n -E 'tacogips/vemna|\.\./vemna|VEMNA_ROOT|vemna-root|tmp/upstream|trees\.json|PinnedTrees' -- crates/tooling/noko-parity` -> no output.
6. `wc -l crates/tooling/noko-parity/src/cli.rs` -> < 1000.

## Done criteria

- [ ] The three failing parity tests pass, and verification 1-6 pass with complete logs.
- [ ] The README is updated.
- [ ] The Progress Log is updated.

## Progress Log

(worker appends entries)

## Amendment requests

(none)
