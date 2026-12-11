# CUTOVER-10C: Git Execution and Remaining Core Encoders

**Status**: Ready
**Plan ID**: IMPL-10C
**Design Reference**: design-docs/specs/design-verification-cutover.md, section 5.2.1
**Depends on**: none
**Created**: 2026-12-11

## Intent and context

`noko-gitexec` digests and several other core records hash `json!` values whose
key order changes with `preserve_order`. The `noko-adapter` test
`git_commit_host::tests::synthetic_port_reaches_discovery_and_rejects_forgery`
probably fails for this reason (verified by IMPL-10L).

**Non-goals**: no change to journal file formats, receipt types or key inputs.

## Tasks

### TASK-1: `noko-gitexec`

| Site | Change |
|---|---|
| `transport_snapshot.rs:123` | Sort the `json!` before digesting |
| `host_identity.rs:66` | Sort the `json!` before digesting |
| `commit.rs:156` `encoded` and the journal key at `commit.rs:219` | Must yield the same digest as `transport_snapshot.rs:123` for equal inputs. Sort where the argument is a `Value`; leave typed records in declaration order |

`transport_snapshot.rs:123` re-derives the key `commit.rs:key` wrote. Prefer
calling one shared function over two copies. `transport_snapshot_tests.rs:136`
derives a third copy; leave the production contract right and adjust that test
helper only if it feeds unsorted bytes in the feature-on lane.

Classify: `transport_transaction.rs:202,207,359`, `transport_journal.rs:70`,
`grant_candidate.rs:119`, `repository.rs:45`, `config_admission.rs:326`,
`transport_process.rs:44`. Tuples of strings are Out.

### TASK-2: Other core candidates to classify and fix

- `noko-dirtxn`: `pinfs/detached.rs:67,88` (bytes compared: Integrity if the value
  is a `Value`), `dirtxn/cleanup.rs:101`, `dirtxn/journal.rs:105,141`
- `noko-work`: `workstore/handover.rs:355-377`, `workstore/takeover/release.rs:123`,
  `workstore/takeover.rs:220,232`, `workstore/start.rs:95,192,453,462`,
  `workstore/request.rs:220,281`, `workstore/orphan.rs:264`,
  `workstore/report.rs:268-308,573`, `workstore/transition.rs:103`. A payload only
  re-parsed by Noko is Out; one compared as text or hashed is Integrity.
- `noko-runner`: `runner/fanout/change_evidence/reduce.rs:383`,
  `runner/fanout/change_evidence/store.rs:161,174`, `runner/rerun/history.rs:23`,
  `dispatch/driver/git.rs:86-87`, `prompt_guard.rs:95`
- `noko-session`: `publication.rs:89`, `local_fanout.rs:214`
- `noko-memory`: `kvstore.rs:179,231,459`, `cache/authority.rs:76`,
  `store/history.rs`, `store/records.rs`, `store/queue.rs:39`,
  `store/snapshot.rs:275`
- `noko-workflow`: `yaml_decode.rs:408`
- `noko-distributed`: `controller.rs:553`
- `noko-jsengine`: `boa.rs:49` (key order visible to scripts through
  `Object.keys`: treat as Wire)

## Test cases

| Situation | Expected |
|---|---|
| Journal key for a fixed binding | Equals a literal digest taken from the feature-off lane, in both lanes |
| `host_identity` digest for a fixed identity | Equals a literal feature-off digest, in both lanes |
| Existing `noko-gitexec` `commit`, `host_identity`, `transport`, `durable_transport` tests | Pass in both lanes |
| Each Integrity site fixed in TASK-2 without coverage | One fixed-bytes assertion beside it |

## Verification

Both lanes:

- `-p noko-gitexec` (whole crate: the digest is used across it)
- for each other edited crate, only the tests of the edited modules

Clippy: each edited crate.

## Shared Contract (binding, read first)

Follow `impl-plans/active/cutover-10-shared-contract.md`: the JSON rule, worker
rules, lane commands and invariants. In short: sort explicitly, never edit
goldens or loosen a check, edit only this plan's `writePaths`, no git writes, no
`cargo fmt`, both lanes must pass, evidence under `target/CUTOVER-FIX/impl/IMPL-10C/`.

## Progress Log

The worker appends: one row per candidate (`file:line | Integrity, Wire or Out |
reason | action`), file hashes, commands with exit status and log path, and
amendment requests.

| Session | Work done | Evidence |
|---|---|---|
| 2026-12-11 | Plan created | - |

## Done criteria

- [ ] Journal key and host identity digests are asserted as literals and pass in both lanes
- [ ] Every candidate listed above has a classification row in the progress log
- [ ] Every Integrity or Wire candidate is fixed and covered
- [ ] Clippy clean
