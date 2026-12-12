# CUTOVER-10J: Formal Registry Snapshot and Harness

**Status**: In Progress
**Plan ID**: IMPL-10J
**Design Reference**: design-docs/specs/design-verification-cutover.md, sections 5.2.1, 5.2.4, 5.2.5
**Depends on**: none
**Created**: 2026-12-11

## Intent and context

Two separate problems:

1. Real drift: commit `296390a` added a fifth
   `Runtime.PkgRegistryResolve/resolveWorkflow` example, but
   `testdata/formal/registry.json` (:3016) still says `examples: 4`, so
   `live_registry_matches_snapshot` fails.
2. Harness code assumes sorted maps. `storediff_specialist`
   `lease_transcript_replays_without_oracle` fails feature-on at "step 0:
   snapshot differs".

`AuditFixture` and `AuditFixturePrivate` errors in the verify log are expected:
`formal/scripts/audit-fixture.sh` requires both fixtures to fail.

**Non-goals**: no Lean source change, no new vectors, no regenerated transcripts,
no timeout change.

## Artifact strategy

Building the oracle creates `formal/.lake` (git-ignored, absent today). It is the
declared artifact root and stays in place for IMPL-10L and the cutover gates.
Install nothing: use the mise-pinned Lean. If the build asks for network access,
stop and report.

## Tasks

### TASK-1: Harness key order

- `crates/tooling/noko-formal-harness/src/registry.rs` `write`: output bytes must
  not depend on the feature. Today's feature-off bytes are the contract.
- `src/storediff/specialist.rs:436` and the values it compares (935 lines; also
  `storediff/specialist/lease_replay.rs`, `storediff/specialist/live.rs`): JSON
  **text** stored inside a `CanonValue` string is compared. Sort the value before
  it becomes text, or read the stored text and the live text through the same
  sorted form. Committed transcripts stay byte-identical.
- Classify the capture and manifest writers in `storediff/transcript.rs:310,315`,
  `storediff/specialist.rs:372-409,695-697,922-924`,
  `storediff/specialist/lease_replay.rs:238-242`, `storediff/session.rs`,
  `storediff/work.rs`, `storediff/migration.rs`, `manifest.rs`, `live.rs`,
  `interop/registry.rs`, `interop/provenance.rs`. Do not edit `canon.rs`,
  `vectors.rs` or `generate.rs` (they are manifest inputs and `canon.rs` already
  sorts).

### TASK-2: Snapshot repair

In order, feature-off, from the repository root:

1. `mise run formal:oracle-build`
2. `mise exec -- cargo run --locked --offline -p noko-formal-harness --bin noko-formal-vectors -- update-registry --oracle formal/.lake/build/bin/noko-oracle`
3. `git diff --stat -- testdata/formal` (read-only) must show `registry.json` with
   exactly one changed line, `"examples": 4` to `5`. Any other difference: restore
   the saved copy, stop and report.
4. `mise exec -- cargo run --locked --offline -p noko-formal-harness --bin noko-formal-vectors -- update-manifest`

Copy `registry.json` and `manifest.sha256.json` to the evidence directory before
step 2. Do not run step 2 in a build that includes `noko-desktop`.

### TASK-3: Formal integrity gate

Run `mise run formal:verify`. A failure inside this plan's `writePaths` is fixed;
otherwise it is logged as an amendment request.

`tier1` and the full `formal:test` run need a quiet host and a settled tree, so
IMPL-10L owns both. Do not run them here.

## Test cases

| Situation | Expected |
|---|---|
| `registry_snapshot` `live_registry_matches_snapshot`, oracle enabled | Passes |
| `manifest` tests | Pass with the updated manifest |
| `storediff_specialist` `lease_transcript_replays_without_oracle` | Passes in both lanes; transcripts unchanged |
| `registry::write` of entries whose values have unsorted keys | Same bytes in both lanes (literal assertion) |

`interop_history` depends on IMPL-10B and is verified by IMPL-10L.

## Verification

- Both lanes: `-p noko-formal-harness`, `binary(storediff_specialist)`, and the new
  `registry::write` test
- Off lane: `NOKO_FORMAL_ORACLE=1` with `-p noko-formal-harness`,
  `binary(registry_snapshot) | binary(manifest)`; the log shows
  `live_registry_matches_snapshot` executed and passed
- `mise run formal:verify` exits 0 and its log says `audit_violations=none`
- Clippy: `noko-formal-harness`

## Shared Contract (binding, read first)

Follow `impl-plans/active/cutover-10-shared-contract.md`: the JSON rule, worker
rules, lane commands and invariants. In short: sort explicitly, never edit
goldens or loosen a check (`registry.json` and `manifest.sha256.json` change only
through TASK-2), edit only this plan's `writePaths`, no git writes, no
`cargo fmt`, evidence under `target/CUTOVER-FIX/impl/IMPL-10J/`.

## Progress Log

The worker appends: one row per candidate (`file:line | Integrity, Wire or Out |
reason | action`), file hashes, commands with exit status and log path, and
amendment requests.

| Session | Work done | Evidence |
|---|---|---|
| 2026-12-11 | Plan created | - |
| 2026-12-12 | Implemented scoped ordering and registry repair; all assigned gates passed on the shared tree. | `tmp/cutover-10-p10-repair/IMPL-10J/` (per-edit snapshots, hashes and complete logs); formal review and serial reconciliation remain downstream. |

### Candidate classification

| Candidate | Class | Reason and action |
|---|---|---|
| `registry.rs` write | Integrity | Snapshot bytes; recursively sorted entries and literal-byte assertion. |
| `storediff/specialist.rs` outbox and modeled snapshots | Integrity | JSON text compared in snapshots; sorted before serialization. |
| `storediff/transcript.rs`, `session.rs`, `specialist.rs`, `specialist/lease_replay.rs` capture manifests | Integrity | Persisted capture bytes; shared sorted serializer and fixed-byte nested-key assertion. |
| `storediff/transcript.rs` work operation | Integrity | Embedded decision Value in typed transcript; sorted without changing typed field order. |
| `manifest.rs` | Out | State is an ordered map. |
| `storediff/work.rs`, `migration.rs` | Out | Typed fixture records or values parsed and compared structurally. |
| `live.rs`, `interop/registry.rs`, `interop/provenance.rs` | Out | Diagnostics, dispatch, or digest readers. |

Per-edit preimages and intent records, including hashes, are in the evidence directory. The registry generator changed only `resolveWorkflow` examples from 4 to 5; the manifest was regenerated afterward. `off-final2.log` and `on-final2.log` each report 9 passed; `oracle-tests-final2.log` reports 6 passed; `formal-verify-final2.log` reports the live registry test passed, no audit violations, and exit 0; `clippy-final2.log` reports exit 0. The first clippy attempt found test modules before production items; they were moved and the final gates rerun. These runs occurred on the shared moving tree; final stable-tree verification belongs to serial reconciliation. No amendment requests.

## Done criteria

- [x] `registry.json` differs from HEAD in exactly one line
- [x] `manifest.sha256.json` regenerated; manifest tests pass
- [x] `lease_transcript_replays_without_oracle` passes in both lanes
- [x] `live_registry_matches_snapshot` passes with the oracle enabled
- [x] `formal:verify` exits 0
- [x] Clippy clean
