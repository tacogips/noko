# ANU-B: Frozen Inventory Seed and noko-audit Integration Tests

**Plan ID**: ANU-B
**Status**: Ready
**Wave**: 2 (depends on: ANU-A)
**Design Reference**: design-docs/specs/design-verification-cutover.md, sections 5.3.2 (seed equality check) and 5.3.3 (re-fixture table)
**Shared Contract**: impl-plans/active/audit-no-upstream-shared-contract.md (binding)

## Intent and context

Create `testdata/audit/frozen-inventory.toml` from the fixed `ea2b038` baseline, prove it with the seed equality check, and re-fixture the noko-audit integration tests onto the ANU-A API. No surviving negative case may be weakened. The currently failing tests come from `target/CUTOVER-FIX/run2/upstream-failures.txt`: ledger_io (3), audit_success (2) and ledger_negative (15).

## Non-goals

- Do not edit `crates/tooling/noko-audit/src/**` (ANU-A), `noko-parity` (ANU-C), the ledgers, `matrix.toml`, `lean_vectors.rs`, `theorem_correspondence*`, `matrix.rs` (tests) or `live_ledger.rs`.
- Do not commit any generator script. Helpers stay under `target/CUTOVER-FIX/run3/`.

## Task 1: seed export and frozen file

1. Export the baseline exactly as in design section 5.3.2. Log to `target/CUTOVER-FIX/run3/ANU-B-export.log`:
   `mkdir -p target/CUTOVER-FIX/run3/seed-baseline && git archive --format=tar --output=target/CUTOVER-FIX/run3/seed-baseline.tar ea2b03859149a0cd46abc4326803418ca1968ba8 testdata/audit/traceability.toml testdata/audit/traceability testdata/parity/inventory/plugins.toml design-docs/specs/command.md && tar -xf target/CUTOVER-FIX/run3/seed-baseline.tar -C target/CUTOVER-FIX/run3/seed-baseline && tar -tf target/CUTOVER-FIX/run3/seed-baseline.tar > target/CUTOVER-FIX/run3/seed-baseline.list`
2. Draft the candidate with an uncommitted helper, `python3 -I target/CUTOVER-FIX/run3/draft_frozen.py`, using `tomllib`.
   - Draft `ids` = every `[[row]].id` of the fragments listed in `<B>/testdata/audit/traceability.toml` `include`, sorted and unique.
   - `addons` = every `[[row]].id` starting with `addon:` in `<B>/testdata/parity/inventory/plugins.toml`, with the prefix stripped, sorted and unique.
   - `surface_cli` = the `cli:` subset of those included row IDs, sorted and unique. It is final as drafted and is never reduced by live IDs (design DD-11).
   - Write the header fields from the shared contract, one array entry per line, as TOML basic strings (escape `"` and `\`).
3. Run the seed-time test (Task 2). Its first failure prints `unexpected_in_frozen` for `ids`, which equals the live noko IDs present in the draft. Remove exactly those IDs from `ids`, then rerun until it passes with all diffs empty. Do not remove anything else, and never edit `surface_cli` to make a test pass.
4. Expected under design DD-11:
   - The removed live IDs include the twelve `cli:workflow definition <action>` IDs.
   - `surface_cli` still contains those twelve IDs.
   - `extract_required_ids(repo_root, &frozen)` reports zero unmapped IDs.
   Record all three facts and the `surface_cli` count in the Progress Log. If `extract_required_ids` still reports `unmapped upstream CLI commands`, stop. Log the IDs as a blocker under "Amendment requests" and do not add exclusions.

## Task 2: tests in `crates/tooling/noko-audit/tests/audit_success.rs`

Replace `pinned_trees()` with a helper that loads the frozen inventory from `testdata/audit` through `load_frozen_inventory`.

- Keep `pinned_inventory_contains_voice_and_host_capabilities_without_duplicates`; renaming it to `frozen_inventory_contains_...` is allowed. It asserts that `extract_required_ids(root, &frozen)` contains `cli:voice listen`, `cli:voice devices`, `hostweb:loopback-listener`, `hostweb:browser-csrf-profile-auth`, `hostweb:machine-apikey-graphql`, `hostweb:config-graphql-chain`, `hostweb:api-v1-routes` and `hostweb:webview-asset-handler`, with no duplicates.
- Keep `audit_detects_removed_voice_and_host_rows_in_synthetic_ledger` with the same assertions on the new API.
- Add a test-only helper `seed_diff(expected: &BTreeSet<String>, candidate: &BTreeSet<String>) -> (Vec<String> /*missing_from_frozen*/, Vec<String> /*unexpected_in_frozen*/)`. Both outputs are sorted.
- Add `#[ignore] frozen_inventory_equals_baseline_seed`:
  - Read `<B>` from `NOKO_AUDIT_SEED_BASELINE`. Panic if it is unset or any of the four inputs is missing.
  - Assert that the `include` set equals the set of `*.toml` files under `<B>/testdata/audit/traceability`.
  - `expected` = included row IDs minus `noko_audit::live_noko_ids(<B>)`. `live_noko_ids` reads only `<B>/design-docs/specs/command.md`.
  - `addons_expected` comes from the export's `plugins.toml`.
  - Load the candidate from the repository's `testdata/audit/frozen-inventory.toml`.
  - `surface_cli_expected` = the `cli:` subset of the included row IDs in `<B>`, computed without reading the candidate.
  - Print both diff lists for `ids`, `addons` and `surface_cli`. Assert all six are empty.
  - Also assert `noko_audit::extract_required_ids(repo_root, &candidate)` is Ok, which means zero unmapped `surface_cli` IDs (DD-11).
- Add `required_workflow_definition_action_missing_from_docs` (routine, not ignored; DD-11):
  - Copy the repo's `design-docs/specs/command.md` into a temp noko root at the same relative path.
  - Load the committed frozen inventory and assert `extract_required_ids(temp_root, &frozen)` is Ok.
  - Remove only `update-prompt` from the `workflow definition` `Actions:` span (rewrite `\|update-prompt` to an empty string in that one line; the span stays valid). Do not touch the ledgers.
  - Assert Err, with the message containing `cli:workflow definition update-prompt` and no other `workflow definition` action.
  - Log: `target/CUTOVER-FIX/run3/ANU-B-workflow-surface.log`.
- Add the routine tests (not ignored), using controlled in-memory sets only:
  - `frozen_seed_check_accepts_intact_seed`: equal sets -> both diffs empty.
  - `frozen_seed_check_rejects_one_omitted_cli_id`: expected = {`cli:a`, `cli:b`, `unit:x`}, live = {`unit:x`}, candidate = expected minus live minus {`cli:b`} -> missing == [`cli:b`] and unexpected empty.
  - `frozen_seed_check_rejects_extra_id`: candidate has an extra `cli:z` -> unexpected == [`cli:z`] and missing empty.

## Task 3: re-fixture support, ledger_negative and ledger_io

- `tests/support/mod.rs` `Fixture`:
  - Drop the `trees` and `path` fields. Add `root: PathBuf` (repo root).
  - Include `frozen-inventory.toml` in `files()`, so it is copied to the temp dir and covered by the existing hash guard in `Drop`.
  - `report()` and `cli_report()` call `load_frozen_inventory(self.dir.path())` and the new `audit_with_evidence(&self.root, ...)`.
  - `cli_report` runs the binary with the contract `check` flags and no `--trees`/`--search-path`. Its current dir must stay the repo root, so `.` is the noko root.
- `tests/ledger_negative.rs`: keep every case and its assertion.
  - `missing_source_tree_is_error` -> rename to `missing_frozen_inventory_is_error`: delete the temp copy of `frozen-inventory.toml`, then expect Err from `load_frozen_inventory`/report (and a non-zero exit from the CLI path, if the old test checked it).
  - `malformed_inventory_is_error`: write malformed variants of the temp frozen file -> each Err: a TOML syntax error, a duplicate ID, unsorted IDs, `decision = "OTHER"`, a missing `surface_cli` key.
  - All other cases (`baseline_matches_committed_registers`, `missing_voice_devices`, `missing_machine_apikey`, `duplicate_row_across_fragments`, `missing_p2`, `missing_wave2_defect_still_required`, `duplicate_defect`, `invalid_waiver`, `added_open_blocker`, `pending_drift`, `missing_and_failed_gate_logs`, `nonexistent_ported_target`) keep their mutation and expected failure unchanged.
- `tests/ledger_io.rs`:
  - Replace `pins()` and `path()` with a synthetic frozen inventory written into the test's temp ledger dir. Its `ids` must cover the synthetic rows the tests expect to be required. Its `surface_cli` must hold only IDs documented in the repo's command.md (for example `["cli:voice devices"]`).
  - The noko root is the repository root, needed for command.md and the design docs.
  - `cli_exit_codes_and_gate_logs` uses the new flags. Add an assertion that `check --trees x` exits with the usage error code.

## Pitfalls

- The seed test must never read the working-tree ledgers. Only `<B>` is read for expected; the candidate comes from `testdata/audit`.
- Do not "fix" a failing negative test by loosening its assertion. If one cannot be expressed without upstream source, log it as an amendment request.
- `NOKO_AUDIT_SEED_BASELINE` is read only in test code.

## Verification (logs in target/CUTOVER-FIX/run3/, each ends with EXIT_STATUS)

1. Seed (ANU-B-frozen-seed.log, copied to `frozen-seed.log`): `NOKO_AUDIT_SEED_BASELINE="$(cd target/CUTOVER-FIX/run3/seed-baseline && pwd -P)" <prefix> cargo nextest run --profile low-mem -p noko-audit --test audit_success --run-ignored only -E 'test(frozen_inventory_equals_baseline_seed)'` -> pass, with printed diffs empty.
2. Probe (frozen-seed-probe.log): create an untracked `testdata/audit/traceability/zz-seed-probe.toml` with `schema = 1` and one valid excluded `[[row]]` whose id is `cli:zz-seed-probe`. Rerun command 1 -> identical pass. Then `rm testdata/audit/traceability/zz-seed-probe.toml` and confirm `test ! -e testdata/audit/traceability/zz-seed-probe.toml`. Also confirm `git status --porcelain testdata/audit` lists only `trees.json` (deleted by ANU-A) and `frozen-inventory.toml` (new).
2b. Surface regression (ANU-B-workflow-surface.log): `<prefix> cargo nextest run --profile low-mem -p noko-audit --test audit_success -E 'test(required_workflow_definition_action_missing_from_docs)'` -> pass. This proves the intact docs are Ok and that removing `update-prompt` gives an error naming `cli:workflow definition update-prompt`.
3. `<prefix> cargo nextest run --profile low-mem -p noko-audit --test audit_success --test ledger_io --test ledger_negative` -> all pass (ANU-B-tests.log).
4. `<prefix> cargo nextest run --profile low-mem -p noko-audit` -> all pass (ANU-B-crate.log). The crate-wide run is justified because the public API changed.
5. `<prefix> cargo clippy --locked -p noko-audit --all-targets -- -D warnings` -> exit 0 (ANU-B-clippy.log).
6. `mise exec -- rustfmt --check --edition 2024` on each owned test file -> exit 0 (ANU-B-rustfmt.log).
7. `git grep -n -E 'tacogips/vemna|\.\./vemna|VEMNA_ROOT|tmp/upstream|trees\.json' -- crates/tooling/noko-audit` -> no output.

## Done criteria

- [x] `testdata/audit/frozen-inventory.toml` is committed-ready, passes the loader, and the seed test passes (logs 1 and 2).
- [x] All 20 previously failing noko-audit integration tests are deleted only where the design says so (none here), renamed per design, or green.
- [x] Verification steps 3-7 pass.
- [x] Progress Log updated with hashes, the removed live-ID count, and the final `ids`/`addons` counts.

## Progress Log

### Session: 2026-12-12 — ANU-B implementation

- Baseline archive SHA-256 `dcd675b08fdfd1dec3b18fe04363bf3db2d6441ddb0a36ef194cc707cbb8a52f`. Candidate inventory: absent → `74ab38c8b4c63142fac19fcdc089588d24e38b6432dde40fc30061cc58e820c6`.
- Removed exactly 308 live IDs from the draft; final counts: ids 1375, addons 153, surface_cli 292. All twelve workflow definition action IDs remain in surface_cli; seed extraction reported zero unmapped IDs.
- Seed and probe each passed with six empty diffs; the transient probe was removed. Workflow action regression passed. Selected integration tests: 25 passed. Full audit crate: 74 passed, one ignored seed test. Clippy and owned-file rustfmt passed. Upstream reference scan had no matches (git grep exit 1). The expected ANU-D matrix change remains present.
- Test file SHA-256 before → after: `audit_success.rs` `3afca63d530148f2c7d879ea2b74b4d7ae0a1e96e90aaaab3c0ef34416149f70` → `c90cb013319bc0fa6f575fcb54f2cc7a434008e0705f5dfdba20465839f0a7c1`; `support/mod.rs` `a750ee6abfe158894cf942e6f45b3a95bdc757397f7c571efd0dc93b9a953df6` → `d660b645c9f8fc2086280921a7d3c812f01dec0c84906108f1cd74cd0da66b15`; `ledger_negative.rs` `05160c6c9572ee3feaea26979eb0a71a85569023ff26d200bf543c124e8a6a28` → `40ec4dddf33aaa70a36b737758d42c89d1481e115dc9368a5fb653b24f0c04f0`; `ledger_io.rs` `6980e52a49bcb5d6f26ed673303e851f2235565dc8825a706a46c400a1d37fea` → `679420f33a5348d7201657293d50a4974581dca8c35ee1d7a82dce0c905f5ebe`.
- Per-edit intentions, snapshots, and complete logs: `tmp/anu-audit-no-upstream/ANU-B/`. Formal review and downstream ANU-C integration follow in later workflow steps.

## Amendment requests

(none)

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 1)

The wave-011 blockers came from `tmp/opus-terra-waves/opus-terra-design-and-implement-review-loop-session-1/wave-011/wave-summary.json`. This amendment only authorizes paths. The design, the contract and the task content are unchanged.

1. **Blocker:** checkpoint amendment for the seed artifacts. **Decision:** ANU-B now owns these exact paths in the manifest `writePaths`. All of them are under the gitignored `target/` and none is ever committed:
   - `target/CUTOVER-FIX/run3/seed-baseline`: directory, extracted baseline. **artifactRoot.**
   - `target/CUTOVER-FIX/run3/seed-baseline.tar`: archive. **artifactRoot.**
   - `target/CUTOVER-FIX/run3/seed-baseline.list`: tar listing, small source file.
   - `target/CUTOVER-FIX/run3/draft_frozen.py`: uncommitted helper, small source file.
   - `target/CUTOVER-FIX/run3/tmp`: absolute TMPDIR scratch for cargo and nextest. **artifactRoot.** Create it with `mkdir -p` and do not snapshot it as source.
   - Verification logs: `ANU-B-export.log`, `ANU-B-frozen-seed.log`, `frozen-seed.log`, `frozen-seed-probe.log`, `ANU-B-workflow-surface.log`, `ANU-B-tests.log`, `ANU-B-crate.log`, `ANU-B-clippy.log` and `ANU-B-rustfmt.log`, all under `target/CUTOVER-FIX/run3/`. Verification step 6 now writes `ANU-B-rustfmt.log`.
2. **Blocker:** checkpoint amendment for the seed probe. **Decision:** `testdata/audit/traceability/zz-seed-probe.toml` is now an ANU-B writePath. It is created and deleted within verification step 2 and must be absent afterwards (`test ! -e`). It is never staged. ANU-B still must not edit any other file under `testdata/audit/traceability/`.
3. **Clarification (ANU-R5-003, already in the manifest reviewContext):** in verification step 2, the `git status --porcelain testdata/audit` output also lists `testdata/audit/matrix.toml` as modified. This is the accepted ANU-D change and is expected, not a blocker. Any other entry, or a remaining `zz-seed-probe.toml`, is a failure.
4. **Unchanged:**
   - No other plan gains or loses paths. ANU-C (wave 3) may reuse `target/CUTOVER-FIX/run3/tmp` only after ANU-B is accepted, so there is no same-wave clash.
   - ANU-A and ANU-D remain accepted dependencies.
