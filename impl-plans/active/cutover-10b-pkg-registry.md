# CUTOVER-10B: Package and Registry JSON Stability

**Status**: Ready
**Plan ID**: IMPL-10B
**Design Reference**: design-docs/specs/design-verification-cutover.md, section 5.2.1
**Depends on**: none
**Created**: 2026-12-11

## Intent and context

Lockfile bytes and workflow-history bundle digests change when
`serde_json/preserve_order` is on. The history defect also fails
`noko-formal-harness` `interop_history` (verified by IMPL-10L after the join).

**Non-goals**: no file-format, lockfile-schema or digest-algorithm change.

## Tasks

### TASK-1: Established defects

| Site | Change |
|---|---|
| `crates/core/noko-pkg/src/lockfile.rs:145` `canonical_bytes` | Sort the value before `to_vec` |
| `crates/core/noko-registry/src/wfhistory/snapshots/bundle.rs:34` `canonical` | Sort the `to_value` result |
| `crates/core/noko-registry/src/wfhistory/inventory.rs:201` `bundle_digest` | Sort `input` before hashing |

### TASK-2: Candidates to classify and fix

`noko-pkg`: `plugin_release.rs:262`, `index.rs:797`, `publish/projections.rs:14`,
`publish/local.rs:501`, `pkgtxn.rs:400-434`,
`package_store/staging/assembly_checkpoint.rs:174`,
`store_txn/flat/early_transfer.rs:134,135,309`,
`store_txn/flat/early_transfer/build.rs:69`, `manifest.rs:525`.

`noko-registry`: `mutable/consolidation.rs:339,353,391`, `mutable/delete.rs:61-91`,
`mutable/pin_receipt.rs:46-53`, `mutable/history.rs:261,520`,
`mutable/registration.rs:67-93`, `mutable/replacement.rs:141,147`,
`mutable/replacement/recovery.rs:89,103`, `mutable/replacement/riela.rs:148`,
`service/editor_settings.rs:178,198`, `gqlprovider/provider.rs:334`,
`gqlprovider/retain.rs`, `gqlprovider/projection.rs`, `wfhistory/snapshots.rs:267,313`,
`routine/service.rs:519,637`, `catalog_owner.rs:100`, `activation.rs:67`,
`compact.rs:183`.

Pitfalls:

- `to_vec(decoded) != stored bytes` checks (pkgtxn, mutable/*, snapshots) are
  integrity checks on typed records. They are stable unless a field holds a
  `Value` or `Map`. If one does, sort that field when the record is **written**
  and keep the exact comparison.
- `definition/document.rs`, `installed_receipt.rs`, `integrity.rs`,
  `plugin_manifest.rs` already sort. Do not edit them.
- Pretty-printed output keeps its indentation and trailing newline.

## Test cases

| Situation | Expected |
|---|---|
| `lockfile_contract` `deterministic_current_and_trusted_digest` | Passes in both lanes, unchanged |
| `history_bundle` `history_bundle_schema1_raw_objects` | Passes in both lanes, unchanged |
| `history_swift_golden` `history_swift_golden_manifests` | Passes in both lanes, unchanged |
| Any Integrity site fixed in TASK-2 without a covering test | One fixed-bytes assertion in a unit test beside it |

## Verification

Both lanes:

- `-p noko-pkg`, `binary(lockfile_contract)` plus tests of each edited module
- `-p noko-registry`, `binary(history_bundle) | binary(history_swift_golden) | binary(history_inventory)`
  plus tests of each edited module

Clippy: `noko-pkg`, `noko-registry`.

## Shared Contract (binding, read first)

Follow `impl-plans/active/cutover-10-shared-contract.md`: the JSON rule, worker
rules, lane commands and invariants. In short: sort explicitly, never edit
goldens or loosen a check, edit only this plan's `writePaths`, no git writes, no
`cargo fmt`, both lanes must pass, evidence under `target/CUTOVER-FIX/impl/IMPL-10B/`.

## Progress Log

The worker appends: one row per candidate (`file:line | Integrity, Wire or Out |
reason | action`), file hashes, commands with exit status and log path, and
amendment requests.

| Session | Work done | Evidence |
|---|---|---|
| 2026-12-11 | Plan created | - |

## Done criteria

- [ ] The three named tests pass in both lanes with no test edits
- [ ] Every TASK-2 candidate has a classification row in the progress log
- [ ] Every Integrity or Wire candidate is fixed and covered
- [ ] Clippy clean
