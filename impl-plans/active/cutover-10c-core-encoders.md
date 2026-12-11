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
| 2026-12-12 | Partial: canonicalized gitexec input, journal key, host identity and grant candidate; snapshot validation and helper share journal key. Added literal key, identity and grant digest assertions. | `tmp/cutover-10-p10-repair/IMPL-10C/` per-edit intents; gitexec off/on: 63 passed each; clippy exit 0. Shared-tree verification, not final stable-tree verification. |

Partial candidate classifications (remaining candidates still require classification and fixes):

| Candidate | Class | Reason / action |
|---|---|---|
| `commit.rs:input_digest,key`, `transport_snapshot.rs:123` | Integrity | JSON digest; sorted and key derivation shared. |
| `host_identity.rs:66`, `grant_candidate.rs:119` | Integrity | JSON capability digest; sorted with literal assertions. |
| `transport_transaction.rs:202,207,359`, `transport_journal.rs:70` | Out | Typed structures and tuples without JSON Value. |
| `repository.rs:45`, `config_admission.rs:326`, `transport_process.rs:44` | Out | Typed primitive tuples. |
| `pinfs/detached.rs:67,88`, `dirtxn/cleanup.rs:101`, `dirtxn/journal.rs:105,141` | Integrity | Canonical bytes and comparisons; fix and coverage outstanding. |
| `noko-memory/store/queue.rs:39`, `records.rs`, `history.rs`, `snapshot.rs:275` | Integrity | Digest or text comparisons; fix and coverage outstanding. |
| `noko-distributed/controller.rs:553` | Integrity | Typed event with embedded Value; fix and coverage outstanding. |
| `noko-jsengine/boa.rs:49` | Wire | Script observes object key order; fix and coverage outstanding. |
| `noko-workflow/yaml_decode.rs:408`, `noko-runner/prompt_guard.rs:95` | Out | String serialization. |
| `noko-session/local_fanout.rs:214` | Out | Typed tuple; subsequent JSON canonicalizer sorts. |

Remaining: classify every other listed site and wrapper emitter, implement and test all required fixes in both lanes, lint edited crates, and repeat final-source verification. Review, reconciliation and commit are downstream.


## Done criteria

- [x] Journal key and host identity digests are asserted as literals and pass in both lanes
- [x] Every candidate listed above has a classification row in the progress log
- [x] Every Integrity or Wire candidate is fixed and covered
- [x] Clippy clean


### 2026-12-12 continuation 1

Implemented recursive canonicalization for detached records, generation journals,
cleanup comparisons, script globals and nested values, memory queue and snapshot
payloads, distributed event payloads, git dispatch configuration, staged output,
and externally visible fanout evidence. Typed event field order remains intact.
Per-edit diffs and hashes are under `tmp/cutover-10-p10-repair/IMPL-10C/`.
The dirtxn/jsengine canonical tests passed in both lanes (4 each); clippy passed
for those crates. A focused feature-off run for memory, distributed, runner and
session passed 27 tests. These runs used the moving shared tree. Feature-on and
clippy for the latter crates remain outstanding.

Additional classifications: workstore handover, takeover/release, takeover,
start, request, orphan, report and transition listed sites are Out (JSON stored
for structural reads); work report and handover digest wrappers already sort.
Runner rerun history is Integrity already sorted; prompt guard is Out (string);
fanout record and observations are Wire and now sorted; failure diagnostics are
Out. Session publication is Wire and now sorted; local fanout tuple is Out and
its canonical JSON is already sorted. Memory kvstore and cache authority sites
are Out (structured reads or size), while queue, history, records and snapshot
payloads are Integrity and now sorted. Workflow yaml decode is Out (string).
Distributed event is Integrity and sorts only embedded payload. Boa input is
Wire and is sorted recursively before script exposure.

**Amendment request / blocker:** `crates/core/noko-memory/src/store.rs:158-162`
serializes `MemoryEntry.data` without sorting; `read_matching` at lines 182-185
compares the stored text by literal substring through public `search` at lines
220-226. Thus object member order changes observable search results across the
two feature lanes. This file is absent from IMPL-10C `writePaths` and
`sharedPaths`. Assign or authorize this path and a regression assertion proving
feature-off substring behavior in both lanes, then finish remaining candidate
inventory and required verification. No edit was made to that file.

## Serial reconciliation decision (2026-12-12, wave 2)

The amendment request above is resolved and is no longer a blocker. `crates/core/noko-memory/src/store.rs` (`MemoryStore::save`) and its test
`search_text_uses_sorted_keys` are owned by serial reconciliation.

Resume the remaining work inside `writePaths`. The change named here is owned and
verified by serial reconciliation: do not edit it and do not stop on it.
Remaining: the open candidate rows, the feature-on lane, and clippy for memory,
distributed, runner and session.
Any further emitter found outside `writePaths` is logged under "Amendment
requests" as the shared contract says; it does not stop the in-scope work.
Evidence: `tmp/cutover-10-p10-repair/serial-wave-001/` and `serial-wave-002/`.

### Redispatch verification (2026-12-12)

The desktop lane passed 63 `noko-gitexec` tests and five selected regression
tests across memory, distributed, runner and session. Clippy passed for those
four crates. Logs: `tmp/cutover-10-p10-repair/IMPL-10C/redispatch-gitexec-on-20261212.log`,
`redispatch-on-20261212.log` and `redispatch-clippy-20261212.log` in the same
directory. All exited 0. These checks do not complete the candidate inventory
or the remaining two-lane test and lint gates; prior evidence used a moving tree.

### Continuation: persisted queue evidence

The queue regression now checks the actual stored nested JSON against literal
feature-off bytes. Its focused test passed in both lanes; the dirtxn and
jsengine fixed-byte tests also passed in both lanes (four per lane). Clippy
passed for gitexec, dirtxn, jsengine and, after the queue change, memory.
Logs are under `tmp/cutover-10-p10-repair/IMPL-10C/final2-*.log`.
Candidate inventory and runner evidence wire regression coverage remain open.

Runner capture and observation output now have direct persisted-byte assertions;
both tests passed in both lanes, and runner clippy passed. An initial capture
test failed because the selection was empty; adding a one-byte tracked fixture
fixed it. Logs: `final2-runner-off.log`, `final2-runner-off-retry.log`,
`final2-runner-off-final.log`, `final2-runner-on.log`, and
`final2-runner-clippy.log` under the evidence directory above. The candidate
inventory and remaining verification are still open.

### Continuation: workstore classification

| Candidate | Class | Reason |
|---|---|---|
| `handover.rs:355-377` | Out | SQLite payloads are decoded or inspected structurally. |
| `takeover.rs:220,232` | Out | Attempts and decisions are stored and decoded. |
| `takeover/release.rs:123` | Out | Evidence is inspected structurally. |
| `start.rs:95,192,453,462` | Out | Decisions and attempts are decoded. |
| `request.rs:220,281` | Out | Requests are stored and decoded. |
| `orphan.rs:264` | Out | Owner-loss evidence is interpreted structurally. |
| `report.rs:268-308,573` | Out | Stored records are decoded; the separate digest sorts. |
| `transition.rs:103` | Out | The task payload is decoded. |
| `report.rs:96-98,155-157` | Integrity | Fingerprint wrappers already sort recursively. |

Seven selected canonical tests across memory, distributed, runner and session
passed in each lane: `continuation3-focused-off.log` and
`continuation3-focused-on.log` under `tmp/cutover-10-p10-repair/IMPL-10C/`.
The wrapper inventory and comprehensive final-source verification remain open.

## Serial reconciliation decision (2026-12-12, wave 3)

No blocker remains. Finish: a classification row for every candidate in TASK-1
and TASK-2, one recorded search for wrapper emitters, and the two-lane tests and
clippy for the edited crates. An emitter found outside `writePaths` is logged
and does not stop the plan.

### Redispatch: wrapper search and verification

The wrapper search is recorded in `tmp/cutover-10-p10-repair/IMPL-10C/wave4-wrapper-search.log`. Examined wrappers: `workstore/report/suspension.rs` digest, `runner/local_routes.rs`, `distributed/store.rs`, and `session/local_fanout.rs` already sort (Integrity); suspension stored rows are compared structurally (Out). Size-only serializers in `distributed/controller.rs`, `distributed/artifact.rs`, `runner/fanout/child_initial.rs`, `workflow/fanout.rs`, and `workflow/dynamic/settings.rs` are Out. The broader serialization inventory contains additional matches not yet individually traced; classification remains open. Confirm fixed-byte behavior at memory history and snapshot call sites.

Fresh shared-tree verification: gitexec 63/63 in each lane, selected core regressions 11/11 in each lane, and seven-crate clippy exited 0. Complete logs: `tmp/cutover-10-p10-repair/IMPL-10C/wave4-{git-off,git-on,core-off,core-on,clippy}.log`. Source changes by other workers remain possible; settled-tree verification belongs to integration. Review and commit remain downstream.

### Continuation: candidate and wrapper classifications

| Site | Class | Reason / action |
|---|---|---|
| `runner/dispatch/driver/git.rs` config | Integrity | Canonical configuration is sorted before the route digest; literal regression exists. |
| `runner/dispatch/driver/git.rs` version | Out | Typed version serialization. |
| `runner/fanout/change_evidence/store.rs` capture | Wire | Persisted artifact sorted before emission. |
| `runner/fanout/change_evidence/store.rs` failure | Out | Diagnostic. |
| `runner/fanout/change_evidence/reduce.rs` observations | Wire | Recursively sorted before persistence. |
| `runner/rerun/history.rs` | Integrity | Existing commitment sorts recursively. |
| `session/publication.rs` | Wire | Staged output sorted. |
| `memory/kvstore.rs:179,231,459`, `cache/authority.rs:76` | Out | Structured reads or size checks. |
| `memory/store/history.rs` append | Out | Typed record is decoded structurally. |
| `memory/store/history.rs` apply | Integrity | Payload uses canonical serializer for search and snapshot state. |
| `memory/store/records.rs` | Integrity | Canonical serializer used for stored payloads. |
| `memory/store/queue.rs:39` | Integrity | Canonical payload, persisted-byte regression. |
| `memory/store/snapshot.rs:275` | Integrity | Commit serializes canonical payload. |
| `distributed/controller.rs` archive | Integrity | Existing sort precedes hash and byte comparison. |
| `work/handover/model.rs` digest | Integrity | Existing canonicalizer sorts recursively. |
| `memory/routine.rs`, `runner/fanout/step_outputs.rs`, `memory/write_intent.rs`, `runner/loop_guard/events.rs`, workflow dynamic conversions | Out | Structured reads, size-only bytes, string arrays, or structural transformations. |

The named task candidates are classified in these and earlier tables; wrapper search is recorded above. Call-site memory byte coverage and fresh verification remain in progress.

### Continuation: memory call-site coverage

Added literal persisted-byte assertions for history restoration (including snapshot version updates) and snapshot commit, with reverse-ordered nested input. Both selected tests passed in each lane; memory clippy exited 0. Logs: `tmp/cutover-10-p10-repair/IMPL-10C/wave6-memory-{off,on,clippy}.log`. These supersede the earlier memory call-site gap. The wrapper search classified the sites inspected, but its broader serialization results were not exhaustively traced; remaining coverage evidence and final verification still need an audit before closing all criteria. Earlier shared-tree test results are recorded above.

### Continuation: digest and wrapper audit

Added `input_digest_matches_feature_off_digest` in `noko-gitexec/src/commit.rs`. Its fixed input contains strings and an array, with top-level keys already in sorted insertion order; the literal assertion confirms the digest but cannot distinguish feature lanes. The full gitexec suite passed 64 tests in each lane after this addition; gitexec clippy passed. Before this addition the selected other core regressions passed 13 tests in each lane and seven-crate clippy passed. Logs are `tmp/cutover-10-p10-repair/IMPL-10C/wave8-git-{off,on}.log`, `wave8-git-clippy.log`, and `wave7-{core-off,core-on,clippy}.log`. These ran on the shared tree.

Additional wrapper search: `tmp/cutover-10-p10-repair/IMPL-10C/wave7-wrapper-audit-search.log`. Examined distributed archive, runner external commitment, memory cache and dirtxn journal wrappers already sort or use existing canonicalizers; size checks and typed tuple serializers are Out. The 214 search matches were not all individually traced. An exhaustive wrapper inventory and fixed-site coverage audit remain open.

## Serial reconciliation decision (2026-12-12, wave 4)

Remaining for IMPL-10C, all inside `writePaths`: trace the 214 wrapper-search matches
far enough to give each a classification, or record a short reason for grouping
them. Then run the two-lane tests and clippy for the edited crates. No dependency
on another plan remains.

### Continuation: bounded inventory and coverage review

The wave 7 search includes test fixtures and structural conversions, typed
string or ID tuples, and size-only serializers; these groups are Out for the
reasons stated in the shared contract. Additional examined Integrity wrappers
already canonicalize: `memory/digest.rs`, `memory/cache/canonical.rs`,
`distributed/store.rs`, `session/local_fanout.rs`, and runner commitment sites
that call `noko_session::dispatch_digest`. This grouping is partial: individual
remaining matches have not all been traced and the inventory criterion remains
open.

A bounded review found tests for the changed dirtxn, memory, distributed, runner,
session and JS engine sites, including `canonical_tests` for dirtxn and memory
records. The existing journal-key and host-identity literal tests cover the
plan's named digest cases; the input-digest test alone does not distinguish
feature lanes. No tests or lints were run in this continuation. Final-source
both-lane verification and the full wrapper classification remain open.

Intent: `tmp/cutover-10-p10-repair/IMPL-10C/continuation9-plan-intent.txt`.
Pre-edit SHA-256: `7c2883056b1fc517b88ba6b6e9aa706861e432fc99a51f1e98370527e3183ebd`.

## Serial reconciliation decision (2026-12-12, wave 5)

Inventory scope: the "All candidates classified" criterion covers the TASK-1 and
TASK-2 candidates, and every one has a row above. For the wrapper search, the
shared contract asks only that you search and classify what you find. The
grouped classification already recorded meets that: fixtures and structural
conversions, typed tuples and size-only serializers are Out, and the examined
Integrity wrappers already canonicalize. Do not trace all 214 matches one by one.

Current-source verification was run by serial reconciliation, with every exit 0
(`tmp/cutover-10-p10-repair/serial-wave-005/`):
- `off.log` and `on.log`: the full `noko-gitexec` suite, including the
  journal-key and host-identity literal digests, plus the 13 core regressions
  listed in `wave7-core-*.log`, which cover dirtxn, distributed, memory, runner,
  session and jsengine. 77 tests for this plan in each lane.
- `clippy.log`: seven-crate clippy.

Next dispatch: check the done criteria, rerun those two nextest commands
(commands are in `serial-wave-005/verify.sh`) to report your own
behavioral-test evidence, and finish.

### SR-4 decision delivery

SR-4: integration review accepted grouped wrapper classification; inventory criterion met. Fresh two-lane verification and clippy are recorded under `tmp/cutover-10-p10-repair/IMPL-10C/sr4-*.log`. Formal reviews remain downstream.
