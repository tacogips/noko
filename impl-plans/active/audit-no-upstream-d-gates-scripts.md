# ANU-D: Cutover Gate, Matrix and Lima/Hygiene Scripts

**Plan ID**: ANU-D
**Status**: Ready
**Wave**: 1 (depends on: none; edits text callers only)
**Design Reference**: design-docs/specs/design-verification-cutover.md, section 5.3.4
**Shared Contract**: impl-plans/active/audit-no-upstream-shared-contract.md (binding; the exact gate string is defined there)

## Intent and context

Callers outside the crates still pass `--trees`/`--vemna-root` or depend on `trees.json`/vemna. Update them so the cutover `audit-check` and `matrix` gates run with no sibling checkout, and so Lima provisioning no longer needs `--vemna`.

## Non-goals

- Do not change gate IDs, the `extraction`, `ledger-negative` or `theorem` commands, other gates, `signoff.toml` (unsigned, so there is no digest to update), `mise.toml`, or the other mise tasks (`p10/lima-provision`, `p10/containers` and `p10/linux-verify` pass `"$@"` through and need no change).
- Do not change the hygiene scanner `scripts/p10/testdata-path-hygiene.py`.

## Tasks

1. `mise-tasks/p10/cutover`:
   - Delete the `audit_root_args=()` line, the `trees.json` comment and the `vemna_root` lines (currently lines 59-63).
   - Replace the `audit-check` `run_gate` line so that both its label string and its executed command equal the contract gate string. Drop `--trees ...`, `--search-path "$PATH"` and the trailing `${audit_root_args[@]+...}`.
   - Keep `env HOME="$task_home" NOKO_STATE_DIR="$task_home/state"` and the `--decisions target/IMPL-07/p7-decisions.md` argument.
2. `testdata/audit/matrix.toml`: set the `audit-check` gate `command` to the byte-identical contract string, in single-quoted TOML as today.
3. `scripts/lima/provision.sh`:
   - Remove `vemna=''`, the `--vemna` option in both case branches and the `trees.json` lookup block (lines 29-35).
   - Remove `$vemna` from the absolute-path loop.
   - In `check()`, remove the vemna mount from `expected`, so it becomes worktree, primary_git and the build dir at `/mnt/noko-build`, and shift the `sys.argv` indices and the passed arguments accordingly.
   - In the yq `expression` python, change the read-only mounts to `(w,g)` and drop `v` from the unpack and the arguments.
   - An unknown `--vemna` now hits the existing unknown-option error path.
4. `scripts/lima/README.md`:
   - Remove `--vemna` from the option list, the "vemna path from trees.json" default sentence and the `<VEMNA_ROOT>` sentence.
   - Mounts are now the worktree and the common Git directory (read-only) plus the build dir.
   - Replace the last paragraph about `--vemna-root`/`NOKO_AUDIT_VEMNA_ROOT` with one sentence: audit commands need no upstream checkout (D-AUDIT-NO-UPSTREAM).
   - Note that an instance provisioned with the old vemna mount fails `--check` once and is corrected by `--apply`.
5. `scripts/p10/test-data-path-hygiene.py`: in `test_detects_home_and_temporary_paths`, drop `'<VEMNA_ROOT>/tmp/x'` from the allowed-values tuple and keep `'target/tmp/x'`. Use a one-element tuple, or iterate over a list.

## Pitfalls

- The gate label (second `run_gate` argument) and the executed argv must match the `matrix.toml` command exactly. The matrix validator compares recorded command strings. Copy the contract string verbatim.
- Do not remove `--decisions`, `--head` or `--root`.
- Bash: keep `set -euo pipefail` behavior. After removing `audit_root_args`, no reference to it may remain.
- Python argv index shifts in `check()` are easy to get wrong. Re-read the final tuple.

## Verification (logs in target/CUTOVER-FIX/run3/ANU-D-*.log with EXIT_STATUS)

1. `bash -n mise-tasks/p10/cutover && bash -n scripts/lima/provision.sh` -> exit 0.
2. `python3 -I scripts/p10/test-data-path-hygiene.py` -> OK (all unittest cases pass).
3. `grep -c -- '--trees\|--vemna\|--search-path\|vemna_root\|audit_root_args\|trees.json\|VEMNA_ROOT' mise-tasks/p10/cutover testdata/audit/matrix.toml scripts/lima/provision.sh scripts/lima/README.md scripts/p10/test-data-path-hygiene.py` -> every count 0.
4. Exact-string check: `grep -F -c 'check --ledgers testdata/audit --nextest-list "$out/nextest-list.json" --matrix testdata/audit/matrix.toml --root "$out" --head "$rev" --decisions target/IMPL-07/p7-decisions.md' mise-tasks/p10/cutover testdata/audit/matrix.toml` -> cutover 1 line (label and argv sit on the same line, so the line count is 1) and matrix.toml 1.
5. `python3 -I -c "import tomllib;tomllib.load(open('testdata/audit/matrix.toml','rb'))"` -> exit 0.
6. `scripts/lima/provision.sh --help` (if supported) or `scripts/lima/provision.sh --vemna /x` -> unknown-option exit 2. Do not run `--apply` or `--check` against a real VM.

## Done criteria

- [ ] Tasks 1-5 are applied, and verification 1-6 passes with complete logs.
- [ ] The Progress Log is updated with pre/post hashes.

## Progress Log

(worker appends entries)

## Amendment requests

(none)
