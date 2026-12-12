# ANU-A: noko-audit Library and Binary Without Upstream Trees

**Plan ID**: ANU-A
**Status**: Ready
**Wave**: 1 (depends on: none)
**Design Reference**: design-docs/specs/design-verification-cutover.md, sections 5.3.1, 5.3.2 (loader, required set, defects) and 5.3.4 (CLI)
**Shared Contract**: impl-plans/active/audit-no-upstream-shared-contract.md (binding; read first)

## Intent and context

Remove every upstream-tree read from `crates/tooling/noko-audit/src`. Add the frozen inventory loader, and switch the audit API to `noko_root + FrozenInventory`, exactly as pinned in the shared contract. Integration tests under `crates/tooling/noko-audit/tests/` are owned by ANU-B. They will not compile until ANU-B lands, and that is expected.

## Non-goals

- Do not edit `crates/tooling/noko-audit/tests/**`, `testdata/audit/**` (except deleting `trees.json`), `noko-parity`, scripts or mise tasks.
- Do not change `AuditSnapshot`, `cutover_ready`, `surface_missing`, `model/**`, `ledger.rs`, `evidence.rs` logic, `matrix.rs`, `live.rs`, `wire.rs` or `test_support.rs` behavior.
- Do not add a new subcommand, a seed generator or a library seed-diff function. The seed comparison is test code in ANU-B.

## Tasks (file-level)

1. `crates/tooling/noko-audit/src/frozen.rs` (new): `FrozenInventory`, `FROZEN_INVENTORY_FILE`, `parse_frozen_inventory` and `load_frozen_inventory`, with the loader rules from the shared contract. Parse with `toml::from_str`. Imitate the error style of `crates/tooling/noko-audit/src/ledger.rs:parse`/`schema` (path-prefixed `AuditError` strings). Add unit tests here.
2. `crates/tooling/noko-audit/src/io.rs`:
   - Delete `TreePin`, `PinnedTrees`, `resolve_tree_roots`, `verify_pins`, `resolve_git`, `verify_tree_with_git` and the `std::process::Command` import.
   - Add `live_noko_ids(noko_root)`. It returns the sorted, unique union of `cli::documented_commands(section(command.md, 4))`, `cli::documented_units(section(command.md, 5))` and `"cli:version"`. Keep the existing fail-closed checks: the `` `noko version` `` presence check and the `voice listen`/`voice devices` row parse.
   - `extract_required_ids(noko_root, frozen)`:
     - Pass `frozen.surface_cli` as the `upstream` argument of the existing `crate::surface_missing` call (design DD-11). Use the live documented commands, the same rename closure and `LEGACY_CLI_EXCLUSIONS`.
     - Error with `unmapped upstream CLI commands: [...]`, listing every missing ID, when the result is non-empty.
     - Return `frozen.ids ∪ frozen.surface_cli ∪ live_noko_ids`, sorted and deduplicated.
   - `extract_required_defect_ids(noko_root)`: generate `F1`-`F11` and `P1`-`P17` as constants (drop the qa-file read). Keep the Wave 2 label loop and the seven design-doc section loops unchanged.
   - Update `audit` and `audit_with_evidence` to the contract signatures. `evidence::verify` gets `noko_root`.
3. `crates/tooling/noko-audit/src/inventory.rs`, `routes.rs`, `connections.rs`: delete the files. Every function in them parses upstream sources only.
4. `crates/tooling/noko-audit/src/cli.rs`: keep `command_cell`, `documented_commands`, `documented_units` and any private helper they call. Keep the non-pinned unit tests for those three functions. Delete `enum_cases`, `direct_family_actions`, `nested_family_actions`, `router_names`, `other_family_actions`, `literal_array` (if unused afterwards), `reconcile_router`, `cache_gateway_actions` and `manual_actions`, plus the test modules `manual_tests`, `tests` (pinned), `nested_tests`, `other_tests`, `router_tests` and `coverage_tests`, together with any test that reads `/Users/taco/gits/tacogips/vemna` or `tmp/upstream`.
5. `crates/tooling/noko-audit/src/lib.rs`: remove the `mod inventory; mod routes; mod connections;` lines, add `pub mod frozen;`, and update the re-exports to the contract list. Update the crate doc line so it no longer says "source inventory adapters".
6. `crates/tooling/noko-audit/src/bin/noko-audit.rs`:
   - Change the flag tables and USAGE to the contract.
   - Delete `read_trees`. The noko root is `Path::new(".")`.
   - `check` and `skeleton` call `load_frozen_inventory(Path::new(&args.values["--ledgers"]))`.
   - Update the in-file unit tests (around lines 250-305) that build `--trees`/`--search-path` argv: they must assert that `--trees` and `--vemna-root` are now rejected as unknown flags.
7. `testdata/audit/trees.json`: delete.

## Key pitfalls

- Do not keep a dead `--search-path` flag. The gate strings in ANU-D drop it.
- Do not read `std::env` in library code (`PATH`, `HOME`, cwd). Only the binary may use `.`.
- The surface input is `frozen.surface_cli`, not `frozen.ids`. `surface_cli` contains documented IDs on purpose: it is the independent baseline that catches a later removal from command.md.
- `extract_required_ids` must still fail when a `surface_cli` ID is neither documented, renamed nor in `LEGACY_CLI_EXCLUSIONS`. Do not weaken this to a warning. Do not add exclusions to make it pass. If the real frozen file trips it (seen in ANU-B), ANU-B logs a blocker.
- Keep `io.rs` and `cli.rs` well under 1,000 lines (they only shrink).
- Keep the `workflow definition <action>` `Actions:` expansion inside `cli.rs:documented_commands` and the `document_tests` module (`skips_entire_option_rows_including_defaults`, `pinned_command_document_expands_aliases_and_actions`; both read only noko's command.md) exactly as they are. Without that expansion, the 12 `cli:workflow definition <action>` IDs in `surface_cli` become unmapped (design DD-11). Delete only the upstream-reading test modules.
- Clippy `-D warnings` will flag now-dead helpers. Delete them rather than adding `allow`.

## Test cases (unit tests in src)

- Valid minimal TOML (2 sorted ids, 1 addon, 1 surface_cli) -> Ok, with fields equal to the input.
- `surface_cli = []` -> Err. `surface_cli = ["unit:x"]` -> Err (no `cli:` prefix). Unsorted or duplicate `surface_cli` -> Err. Missing `surface_cli` key -> Err.
- File absent -> Err mentioning the path.
- `ids = []` -> Err.
- `ids = ["b","a"]` -> Err (unsorted). `ids = ["a","a"]` -> Err (duplicate). The same two cases for `addons` -> Err.
- `schema = 2` -> Err. `decision = "X"` -> Err. `riela_revision = "53f3a229"` (short) -> Err. Uppercase hex -> Err.
- Extra key `trees = 1` -> Err (unknown field). Malformed TOML -> Err.
- `extract_required_defect_ids` on the repo root -> Ok, containing `F1`, `F11`, `P1`, `P17`, `W2-D21-08`, `U-P8-04`. Count = 28 + 10 + 12 + 12 + 10 + 10 + 11 + 13 + 4 = 110.
- `live_noko_ids` on the repo root -> contains `cli:voice listen`, `cli:voice devices` and `cli:version`, sorted and unique. It also contains all twelve `cli:workflow definition {history,show,diff,update,update-prompt,restore,undo,redo,import,export,prune,purge-history}` IDs.
- `extract_required_ids` with a synthetic frozen whose `surface_cli` includes `cli:workflow definition bogus` -> Err naming that ID.
- `extract_required_ids` with a synthetic frozen whose `surface_cli` includes an unknown `cli:not-a-command` -> Err naming it. With `cli:workflow package` (renamed) or `cli:ask` (legacy exclusion) -> Ok.
- `extract_required_ids` on the repo root with `surface_cli = ["cli:workflow definition update-prompt"]` -> Ok, and the result contains that ID and the frozen `ids`.
- Binary unit test: argv containing `--trees x` -> usage error.

## Verification (each command logs to target/CUTOVER-FIX/run3/ANU-A-*.log with EXIT_STATUS)

1. `... cargo nextest run --profile low-mem -p noko-audit --lib --bins` -> all pass (ANU-A-lib.log).
2. `... cargo build --locked -p noko-audit --bins` -> exit 0 (ANU-A-build.log).
3. `... cargo clippy --locked -p noko-audit --lib --bins -- -D warnings` -> exit 0 (ANU-A-clippy.log). `--all-targets` runs at integration.
4. `mise exec -- rustfmt --check --edition 2024 crates/tooling/noko-audit/src/lib.rs` and the same for each owned `.rs` file -> exit 0.
5. `git grep -n -E 'tacogips/vemna|\.\./vemna|VEMNA_ROOT|tmp/upstream|trees\.json|PinnedTrees|rev-parse' -- crates/tooling/noko-audit/src` -> no output (ANU-A-grep.log).
6. `wc -l crates/tooling/noko-audit/src/*.rs crates/tooling/noko-audit/src/bin/*.rs` -> every file < 1000.

## Done criteria

- [ ] `frozen.rs` exists and the loader rules are covered by unit tests.
- [ ] `inventory.rs`, `routes.rs`, `connections.rs` and `testdata/audit/trees.json` are deleted.
- [ ] Contract signatures compile and are re-exported from `lib.rs`.
- [ ] Verification steps 1-6 pass with complete logs.
- [ ] Progress Log updated with hashes and results.

## Progress Log

(worker appends: timestamp, file, pre/post sha256, intent, command, exit status, log path)


### Session: 2026-12-12 ANU-A implementation
- Implemented the accepted shared contract; strict surface mapping, documentation parsing and surviving audit checks remain in place.
- File SHA-256 preimage -> final and intent:
  - `crates/tooling/noko-audit/src/cli.rs`: `5d5531f74404be4ed6fe0eb0f0929ab0a0a2257695652c40a26e721bc3b8dc97` -> `2c6db7207762e6f784b42c37d7034fb9a3deb8b1d6c0f2481270f7f21ce29562`; Retain Noko documentation parsers and tests; remove upstream-only parsers and tests.
  - `crates/tooling/noko-audit/src/connections.rs`: `7fd07fb83b4adbe0d9cdea8015b647589ec2f762169fca16b85b3bb90a79c8a5` -> `deleted`; Delete upstream-only source or tree pins.
  - `crates/tooling/noko-audit/src/frozen.rs`: `7193b2071acf65005da622e8323ab68fe7c4dd878952214eac4b88db6e2f2b0c` -> `613625f00afdbe18d7618f48aed6dffcb5fbe1b4b59e1cad859bbfcf65b09ff6`; Distinguish duplicate from unsorted inventory errors
  - `crates/tooling/noko-audit/src/inventory.rs`: `b5d25230976a8392ac3b51cd9ce70346951b6c925a65a2eed1d20e51a8935231` -> `deleted`; Delete upstream-only source or tree pins.
  - `crates/tooling/noko-audit/src/io.rs`: `4071b5ea6fc20b1771bcf55a1b002138a351a02d6ec174c962ee31ebbb87a143` -> `1f7a543edec428795937338cceff41a6423a225bd39be3e2e904c3e5d61087fe`; Replace pinned tree extraction with frozen and live inventories while preserving evidence and defect checks.
  - `crates/tooling/noko-audit/src/lib.rs`: `f49eee4967a02de50252d4688129752243ffd4165c194244d664a88985095885` -> `b1c4cc0459c5d5998bd2849ea6bf58e45083eb3edfa3c4f3988c50641336cae3`; Expose frozen API and remove upstream parser modules.
  - `crates/tooling/noko-audit/src/bin/noko-audit.rs`: `25e88075bd7eee2655b8cb9475a3b08d05b52097c775273c97110a923d1775d7` -> `6bf67006ae36d8b54851115cbfd469f0a6909528ed0efaa4967c21c2c24c10e6`; Remove obsolete flags and load the frozen inventory for audit commands.
  - `crates/tooling/noko-audit/src/routes.rs`: `dc612a1e09cd765886e0a2a1a0715c384a4b7b856528766f6ad490b1f82fbb1b` -> `deleted`; Delete upstream-only source or tree pins.
  - `testdata/audit/trees.json`: `2231ae9eb5e3aa70cc37f9e7cf6039184845e7a62ca5c8399dd4c87fe8c02565` -> `deleted`; Delete upstream-only source or tree pins.
  - `crates/tooling/noko-audit/src/frozen.rs`: absent -> `613625f00afdbe18d7618f48aed6dffcb5fbe1b4b59e1cad859bbfcf65b09ff6`; add validated frozen inventory and tests.
- Verification on shared moving tree: scoped nextest 20 passed; binary build, clippy and rustfmt passed; upstream-reference search had no matches (exit 1); all source files under 1,000 lines. Complete logs: `tmp/anu-audit-no-upstream/ANU-A/`.
- ANU-B owns the frozen inventory data and integration fixtures. Formal review and final integration remain downstream.

## Amendment requests

(none)
