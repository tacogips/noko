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

### Session: 2026-12-12

Implemented recursive sorting at the three established sites and the candidate
encoders below. Fixed-byte tests cover newly identified integrity encoders.
Per-edit intentions and pre/post hashes are in
`tmp/cutover-10-p10-repair/IMPL-10B/rust-coding-*-intent.txt`.
Concurrent fanout verification below is moving-tree evidence.

| Candidate | Classification | Reason and action |
|---|---|---|
| pkg `plugin_release.rs:262` | Out | Reparsed subset, not byte-compared; unchanged. |
| pkg `index.rs:797` | Integrity | Generated index compared to stored bytes; sort before pretty serialization. |
| pkg `publish/projections.rs:14` | Integrity | Generated projections compared as bytes; sort before pretty serialization. |
| pkg `publish/local.rs:501` | Out | Fully typed publication record; unchanged. |
| pkg `pkgtxn.rs:400-434` | Integrity | Typed records preserve declaration order; exact checks unchanged. |
| pkg `package_store/staging/assembly_checkpoint.rs:174` | Integrity | Typed claim; stable, unchanged. |
| pkg `store_txn/flat/early_transfer.rs:134,135,309` | Integrity | Typed state and envelope; stable, unchanged. |
| pkg `store_txn/flat/early_transfer/build.rs:69` | Integrity | Typed witness; stable, unchanged. |
| pkg `manifest.rs:525` | Out | Typed manifest and BTreeMap; stable, unchanged. |
| registry `mutable/consolidation.rs:339,353,391` | Integrity | Typed records; exact checks unchanged. |
| registry `mutable/delete.rs:61-91` | Integrity | Typed records; exact checks unchanged. |
| registry `mutable/pin_receipt.rs:46-53` | Integrity | Typed records; exact checks unchanged. |
| registry `mutable/history.rs:261,520` | Integrity | Typed records; exact checks unchanged. |
| registry `mutable/registration.rs:67-93` | Integrity | Typed records; exact checks unchanged. |
| registry `mutable/replacement.rs:141,147` | Integrity | Typed records; exact checks unchanged. |
| registry `mutable/replacement/recovery.rs:89,103` | Integrity | Typed records; exact checks unchanged. |
| registry `mutable/replacement/riela.rs:148` | Out | Journal is reparsed, not byte-compared; unchanged. |
| registry `service/editor_settings.rs:178,198` | Integrity | Payload digest and definition revision depend on bytes; sort values. |
| registry `gqlprovider/provider.rs:334` | Integrity | Definition bytes determine revision; sort value. |
| registry `gqlprovider/retain.rs` | Integrity | Existing canonicalizer sorts recursively; unchanged. |
| registry `gqlprovider/projection.rs` | Out | Serialization measures size only; unchanged. |
| registry `wfhistory/snapshots.rs:267,313` | Integrity | Typed snapshot manifests; exact checks unchanged. |
| registry `routine/service.rs:519` | Out | Diagnostic recovery evidence; unchanged. |
| registry `routine/service.rs:637` | Integrity, Wire | Stored and externally consumed event JSON; sort value. |
| registry `catalog_owner.rs:100` | Out | BTreeMap serialization is stable; unchanged. |
| registry `activation.rs:67` | Out | BTreeMap serialization is stable; unchanged. |
| registry `compact.rs:183` | Out | Fully typed cards; unchanged. |

Production emitter searches also found existing recursive sorting in pkg
`integrity.rs`, `installed_receipt.rs`, `plugin_manifest.rs`, and registry
`definition/document.rs`; no additional required source fixes identified.

Verification logs, full commands, exit statuses and per-command diff hashes are
in `tmp/cutover-10-p10-repair/IMPL-10B/` and mirrored under
`target/CUTOVER-FIX/impl/IMPL-10B/`. Lockfile off/on passed 4/4 each;
history off passed 7/7; history on failed 1 of 7 (exit 100); new pkg
unit tests passed 2/2 in each lane and registry unit tests passed 3/3 in each
lane. Clippy passed (exit 0). Stable-tree verification remains for the join.

**Amendment request:** `crates/core/noko-registry/tests/history_swift_golden.rs:27`
directly serializes `to_value(&manifest)` without sorting, bypassing the fixed
production encoder, so the desktop lane fails at line 28. This file is outside
the plan's write paths. Reconcile the test's canonicalization with the accepted
design without changing fixture bytes or typed-struct serialization order, then
rerun the failing lane. Evidence: `registry-desktop.log`.

## Done criteria

- [x] The three named tests pass in both lanes; SR-1 accepts the test-side sort
- [x] Every TASK-2 candidate has a classification row in the progress log
- [x] Every Integrity or Wire candidate is fixed and covered
- [x] Clippy clean (moving tree)

## Serial reconciliation decision (2026-12-12, wave 2)

The amendment request above is resolved and is no longer a blocker. `crates/core/noko-registry/tests/history_swift_golden.rs` is owned by serial
reconciliation. The test encodes a `Value` itself, so no production change can
make it pass feature-on; it now sorts that value. Fixture bytes and the exact
comparison are unchanged. Integration review decides whether this deviation from
"without edits" is accepted.

Resume the remaining work inside `writePaths`. The change named here is owned and
verified by serial reconciliation: do not edit it and do not stop on it.
Remaining: confirm both lanes and clippy, then close the criteria.
Any further emitter found outside `writePaths` is logged under "Amendment
requests" as the shared contract says; it does not stop the in-scope work.
Evidence: `tmp/cutover-10-p10-repair/serial-wave-001/` and `serial-wave-002/`.

### Redispatch verification (2026-12-12)

Both lockfile lanes passed 4/4, both history lanes passed 7/7,
package unit lanes passed 2/2, registry unit lanes passed 3/3, and
clippy passed. Logs: `tmp/cutover-10-p10-repair/IMPL-10B/redispatch-*.log`.
The shared tree changed during verification; final integration must establish
source-matched evidence. The no-test-edits criterion remains open pending the
serial reconciliation and integration decision above.

### Integration decision delivery (2026-12-12)

SR-1 accepted by integration review; test-side sort retained; golden bytes and exact comparison unchanged.
Fresh verification: lockfile 4/4 and history 7/7 passed in each lane;
clippy exited 0. Complete logs and exit statuses are in
`tmp/cutover-10-p10-repair/IMPL-10B/sr1-final-*.log`. These runs use the shared
tree; final combined-tree verification and formal review remain downstream.
