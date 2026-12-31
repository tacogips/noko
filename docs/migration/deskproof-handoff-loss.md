# Prepare expiry while the parent is writing

## Invariant and decision

For one pinned store, slot, generation, ticket and child, the reserving
writer excludes every other writer from locked validation through the
Prepare callback and the decision to refuse or publish. On refusal it
leaves the selection, next session and image unchanged and releases its
lock before reporting the completed transaction. It can do this while
the parent's Prepared write is suspended. In the two isolated histories
there is no other holder. Once free after refusal the store stays free
through observation, failed persistence and reap. No ack, reservation,
run directory, Start, dispatch, issue or journal may follow this loss.
The first failure and observed result agree forever. Failure of the
parent write latches quarantine even if the named predecessor is intact.

**Keep exact replay open.** At row 10 the unchanged model requires
`keyHeld = true`. Successful native observation requires the same
projection to be false. This is an unsatisfiable conjunction for either
start. The proposed additional relation checks actual exclusion and
release on those histories independently. It cannot certify equality,
replace a positive word or change a verdict.

This is a design amendment to [current](deskproof-handoff-current.md)
and [settlement](deskproof-handoff-counterexample.md), based on source
at 50c5bd8ee. Only the account of the current parked observer below
supersedes the earlier source description. Retain the requirements of
both documents, [private seams](deskproof-private-seams.md), transport
and launch ABI. No verification performed.

## Evidence boundary

Preserve the three supplied files under `.riela/incoming` unchanged.

* `bound-reserve1.log` reports runner completion 0 for the serial ceiling
  and independent ticket controls. Both named expiry runs failed with
  checkout runner exit 1 and missing clean companion completion. Retain
  the printed original run location and obtain the complete manifests,
  streams, first differences, abort, cleanup and process receipts from
  the coordinator before attributing a failure. Neither a row nor a
  field is printed here.
* `reserve-prefix1.log` has only a diagnostic header.
  `reserve-prefix-observe1.log` repeats that header, including
  `0e875a09f9b2d926de77cf8b9ab83b086d1327d4` and three digests, and
  prints runner completion 0. Preserve the full tuple. Neither file
  establishes a bound positive word, a particular length or a gate exit.

Keep the older spawn.turn step 5 failure, both original exhaustive red
logs and exact frozen module, violation traces, 11-row preimages and
12-row prefixes with all hashes and receipts as indexed by settlement.
Frozen schema 2 first disagrees at 11 when the tag alone changes.
Current schema 3 predicts AdmissionInterrupted at 9, observes it at 10
and keeps both at 11. These are separate from the lock discrepancy.
Retain the first actual mismatch even if admission, timing, history or
another field fails earlier. Preserve the full failing input, shortest
reproducing prefix and last good preimage per start. No suffix credit
after abort and no retry to select a favorable race.

## Exact cuts

Use `tests/deskproof/handoff.qnt` runs
`physical_expiry_pre_sync_regression_run` and
`physical_serial_expiry_pre_sync_regression_run` (735–749). Count init
as 0. Start with serial 0 or 2^56−2 and hub 0 respectively. At 1–6
publish successor with key 1, take that serial (1 or 2^56−1) with key
1, allocate ticket 1, review B Concurrent, launch 1 Concurrent, spawn.
Keep all operands, bindings, results, history and dispatches. One Jobs,
owner, hub, selection and child, slot 0 generation 1, both other slots
idle, no peer, extra service turn or intervening successful sync.
From 7 through 11 named and saved stay Intent, session next 1, zero
rows, child Intent in the model. The parent retains the pid and birth
until reap. The owner remains bound. Public view stays busy Pending.

| Row and event | Unchanged logical postcondition | Required independent physical evidence |
| --- | --- | --- |
| 7 enterKey | held, no pending write | Intent flushed, before-prepare gate reached inside locked visitor, fresh contention |
| 8 frame Prepare 1 | held, pending Prepared, Pending | accepted frame, matching sealed temporary, live Before_File_Sync, contention, parent parked |
| 9 loss expiry | held, pending, live false, stop, Requested, tag only | deadline crossed, no parent stop yet, fresh probe may contend or acquire, report may already exist but has not been consumed |
| 10 childFailure | held, pending, Requested, result AdmissionInterrupted | same parked hook, complete matching report, false Prepare, free on independent probes, no parent stop or reap |
| 11 persist broken | held, pending cleared, Requested, unblocked, immutable pair | failed file sync, free, failed latch, stop_at set, channel closed, internal Requested, no publication of Requested |
| Independent continuation | no extra row in either word | exact wait, blocked reaped Indeterminate, failed recovery leaves snapshot and disk unchanged |

At 8 require a contention sample wholly before deadline. A later sample
may straddle expiry even before the loss request. Order all probes by
actual invocation and return, including pre-action, hook, action and
post-action samples. A sample ending before the deadline must contend
during this locked interval. A free sample needs a possible release
after expiry and before its successful acquisition. Permit contention
after expiry until release. A straddling interval cannot date release.
Require one consistent order for **all** samples, including ties, with
no free-to-held reversal after acquisition by the child and subsequent
release. The report establishes an upper bound on release. It does not
date release at callback return. Never infer child ownership from
contention outside the pinned single-writer fixture.

## Why step 10 cannot match

1. In handoff.qnt enterKey sets the bit. The accepted frame,
   lossWithPrediction, observeChildFailure and writeWithSettlement
   preserve it (206–252, 267–276, 392–426). Neither reserve nor exit
   occurs. This follows from the transitions even without a directed
   assertion mentioning the bit.
2. In odin/desktopjobs/child_darwin.odin child_parent_live requires
   time strictly below deadline. Without Prepared_Ack the barrier
   stops and returns false. In odin/instancehost/run_darwin.odin
   visit_reserve returns an empty change with AdmissionInterrupted.
   In odin/instances/execution_darwin.odin execution_transact locks
   the freshly opened root, visits under lock, skips db_apply and
   publish_db for None and defers close on return. The close result
   is discarded there. Require real acquisition evidence for release.
   The success path instead holds through publish_db and returns before
   the Reserved callback. Neither app.lock, lifetime fd 4 nor recovery
   field locked denotes this flock.
3. In tests/deskproof/private/desktopjobs/child/main_darwin.odin
   prepare records the callback before leaving the visitor. Only after
   host.run_desktop returns does main publish result then completion,
   before the optional Refused notice and exit. In handoff_steps_darwin.odin
   handoff_park handles childFailure **inside** Before_File_Sync via
   handoff_parked_report (1752–1794, 1956–2002). It uses file readiness
   and exact reads, then requires handoff_store_probe success with
   f.store_locked false. It does not call handoff_failure_report.
   That separate path peeks exit outside the parked exchange. Completion
   here proves neither exit nor wait ownership.
4. handoff_loss samples after deadline. handoff_project copies
   f.store_locked to keyHeld. The separate native sample saves and
   restores that field around another probe (1346–1353). Thus at 9
   a held projection and free raw sample can coexist. At 10 the
   report probe has already set the projection false. In
   tests/deskproof/replay/handoff/replay_darwin.odin check_native_cut
   omits the generic raw equality on loss and childFailure, but
   check_callback independently requires native.callback.lock_released
   and exchange_rows still invokes compare_projection_cut for every
   field including s.keyHeld (374–401, 485, 538–542, 765–785).
   If all earlier comparisons succeed, the step 10 comparison must
   fail, expected true, actual false. Free at the loss action can
   already fail step 9. This prediction is from source.

There is also no immediate parent publication at the deadline.
handoff_project folds loss into stop and Requested. Keep that comparison
and independently require actual s.last Pending, stop_at zero, local
channel open, no pending cancellation in this fixture and unchanged
snapshot while parked. In odin/workerhost/desktop_job_darwin.odin
desktop_slot_write has written the temporary before the hook. In
odin/desktopjobs/slot_darwin.odin slot_write latches failed on return,
request_stop closes and sets internal status without show. slot_wait
drains stopped on exact exit and slot_block publishes Indeterminate.
slot_recover returns on failed. Thus an exact unblocked wait and Idle
retirement in physical_settlement_retirement_run cannot describe this
same failed service. Retain that positive separately.

## Reconciliation limits

Extending production exclusion until parent persistence or reap would
contradict free acquisition at completed refusal. Delaying completion
until parent release also creates a cycle here. The parent cannot leave
the hook until observation, which requires completion. Holding a duplicate,
transferring or reacquiring the lock, inventing a second holder or parking
the child after publication still fails the free probe or the required
release/progress contract. An earlier public stop or recycling failed
Intent would break independent publication and quarantine controls.
Strengthening close error handling could improve diagnostics but cannot
make true and false coincide.

A separate refinement can relate an outstanding logical key to a
**returned** physical writer only for an evidenced refusal with no
effect. The logical bit remains exactly as specified. Keep both values
and their inequality visible. Do not clear it on loss or observation,
derive it from pending, cache contention, alter the comparator, or
reinterpret the native observation. In particular the Active
PreparedReceived implication and competingReserve Blocked implication
at 543–544 still apply, including after receipt loss. Receipt is outside
this relation. A real contender after refusal can acquire and win if
next still matches, where a Confirmed peer in the logical graph would
be Blocked. Conversely a logical held sample after completed refusal
has no isolated physical witness. A post-receipt abstract win cannot
justify interrupting the locked visitor. No global bisimulation follows.
Replacing exact native equality with refinement as acceptance would
require an explicit contract decision and would leave the old equality
unsatisfied. No such replacement is proposed here.

## Additional finite model for review

Propose a separate `tests/deskproof/handoff_loss.qnt`, module
`handoff_loss`, with no change to handoff.qnt, its discovery or its ITF.
Use two initializers init and serialInit, a finite record x and last
operation with all inputs (initially init). Store the start, logical row,
current event operands, writer stage, parent stage, actual lock, expiry,
callback result, report publication and observation, failure tag and
observed pair, saved/named/temp phases, sync stage, ack count, stop_at
presence, channel, failed, internal/public status, busy, blocked, reaped,
next, rows and downstream effects. Use finite enums and booleans, exact
serial and ticket constants, and ordered clock regions relative to the
real deadline. Keep raw times and identities in native evidence. Save
previous pair, writer, lock and failed on every edge for independent
transition assertions. Use one total record update per action, retaining
all unmentioned fields. Distinguish initial absence from successful
outcomes. No new exact algorithm or Lean change.

* Encode 1–8 as guarded consecutive inputs above, checking each operand
  and predecessor. Acquire at 7, enter callback and park at 8. Track
  the reference key independently from enterKey, reserve and exit.
  From 8 enable deadline once. This is an internal time event, separate
  from sampling loss. Only after deadline allow the child chain
  Waiting → ReturnedFalse → RefusedUnderLock → Released → ResultWritten
  → CompletionWritten. Only release clears actual ownership. No parent
  advance in this chain. Allow row 9 once after deadline at **any**
  chain position, recording the sample and latching the prediction.
  Row 10 requires row 9 and CompletionWritten, consumes the report once
  and samples again. Do not guard on the expected lock value. Assert it.
* Implement each probe as a bounded request, sample, return sequence
  with the sample reading actual ownership at one point. Interleave
  child edges across probes, never across a single atomic sample.
  Include the hook and pre/post probes in source order, with a finite
  cursor per row. Hidden transitions have their own operation and
  inputs and never dispatch an old action. Do not assume a callback
  timestamp reveals the exact close. If observations admit several
  placements retain all consistent paths. Reject an empty set.
* After 10 only the requested broken input releases the hook. Split
  fault installation, After_File_Sync and restoration, write failure,
  stop and row 11 reply in order. No rename or successful sync.
  Add separate continuation states for child exit (possible any time
  after completion), sole exact wait after 11 and exit, blocked
  publication and recovery refusal. Keep exit independent of report
  consumption. No uncertainty path earns exact wait. End only after
  the recovery check, with terminal stutter. No invented wait row.
* Check exclusion through decision, free after release, report ordering,
  monotone probes, immutable classification, no grant or store effect,
  no premature internal/public update, failed quarantine and no reuse
  as separate invariants. Check definedness and absence of nonterminal
  dead ends. For the driven schedule give each once-only child, parent
  and probe substep a bit consumed on completion. Every nonterminal
  edge consumes one previously unused bit, no backwards edges or idle
  loop. With the specified inputs, clock advance, returning calls and
  scheduled participants this gives finite progress through observation,
  fault and wait. Check reachability of both loss sample values and
  both completion orders relative to row 9 for each start where
  feasible, including release between probes. Keep actual timeout,
  failed cleanup or missing process receipts open.
* Join the two independently generated inventories by start and ordered
  dispatched inputs. Project internal edges to epsilon, preserve each
  visible event exactly once and compare every original typed row with
  its unchanged reference including history. For the physical side
  check the table and all native observations separately. Record the
  logical stop obligation versus internal stop versus publication, the
  held/free pair, and report versus process state explicitly. By
  induction the prefix advances identically through 8. Deadline and
  child edges leave the reference fixed. Sampling 9, observing 10 and
  failing 11 each advance it once with the specified results. Conversely
  each word admits a schedule with observation after completion and
  either early or late release relative to 9. Enumerate both directions,
  reporting unmatched edges, extra continuation and all unequal fields.
  This is correspondence of words only. Keep every other old word and
  reachable state under its original checks, with no filtering by the
  smaller model.

## Smallest independent native witness

First use the two existing Concurrent Pipe cases of broken_prepare_run
in tests/deskproof/private/desktopjobs/handoff_darwin_test.odin
(2073 onward), serial seeds 0 and ceiling−1, ticket seed 0. For a later
approved edit limit the initial observation to this file. In physical_sync
at Before_File_Sync after writer validation and before substitution,
record a pinned fresh contention probe while live and a free probe
immediately after observe_finished succeeds, before the existing second
writer validation. Reuse probe_store_lock's openat, pin, LOCK_EX|LOCK_NB,
immediate errno, checked unlock and close discipline. Preserve the
existing before-prepare and after-write probes. Capture bounded values
in Physical_Write and assert outside the callback, with no testing IO
inside the critical section. Keep fault attribution and restoration
intact, including revalidation of the candidate and errno reset.
Read the same slot's internal state, stop_at, failed, channel and ack
and compare the published view to the saved pre-call snapshot using
the existing synchronization. Record callback and probe clock brackets,
identity, stage and occurrence. No extra writer, service, show or wait.

This standalone observe_finished already requires an exact exit peek.
Its free sample is later than the parked report and cannot prove that
earlier instant. For the parked cut use the existing companion report
probe and independently decoded Native_Cut groups 3, 4, 5, 6 and 7
alongside selection and spawn. Preserve diagnostics through the first
failed comparison. If abort or earlier failure prevents a cut, leave it
open. A later separately reviewed read-only consumer of complete bound
samples would need its own evidence identity and full positive and
negative controls. No new route, bypass, wire edit or altered observation
in the initial increment.

Require exact callback vector Prepare, session 1, entry by live hook,
return at or after deadline, false, matching pid/birth/ticket/generation/
deadline and Intent. Require distinct pinned exact result
`false/Starting/0/AdmissionInterrupted` and completion, stable rereads
after write and reap. Keep calibrated pipe EINVAL, exactly two file
hooks, restored description, retained temporary and predecessor, no
directory hook, zero ack events, unchanged raw image and independent
post-return store read, run-1 ENOENT, exact exit 1 and raw wait 256.
No direct syscall return claim from errno. Keep no-fault, duplicate,
decoy, later failure, directory failure, Reserved and successful
reservation controls. The latter must contend through Prepared receipt
and publish one Starting row with next 2 before free observation.
Keep original deadlines, budgets, isolated ownership and cleanup.

For each start require model mutants releasing during live Prepare,
retaining through completion, reporting before refusal, granting after
expiry, publishing Requested while parked, changing the settled pair
and allowing failed reuse. Refute the corresponding invariant at the
intended edge, retaining the valid prefix. Independently pair real
unaltered native samples with single changes in owned test copies
only. Invert contention at 8 or acquisition at 10, replay a stale
sample, swap pin or occurrence, substitute a non-contention error,
omit unlock or close success, change callback time, boolean, identity
or report byte, swap internal/public status after failure, inject an
ack or image change, clear failed or claim Idle after reap. Require
the exact first field and occurrence with the same good preimage.
Use real held and free probe calibration on an independent scratch
directory outside the history. Never manufacture contention in the
target or count an earlier transport refusal as detection.

## Gates remain open

Coordinator only, after independent review. Check and simulate the
additional model at both starts, directed orders and Rust 1000 × 60
seed 12345, then exhaustive Veil invariants and Rust-first refutations
20000 × 60 seed 42 before dependent edits. Preserve readiness, formal
wrapper, exact input/import/options/tool/pin keys, intact-log reuse,
180-second search limit, two heavy slots and all no-verdict rules in
current. Record commands, complete absolute logs, final exits, counts,
pins and first differences. Bind current replay separately.

Retain all current gates, including 34 safe conjuncts, stability and
classification, definedness, 12 exhaustive obligations, 7 + 8 violations,
six prefix checks, four Execution theorems and mutations, 69 directed
words / 1081 rows, 1000 × 61 rows per original start at seed 12345,
directed-only independent ticket, frozen negatives, standalone and
transport inventories and the open state-count target. No bound,
tier, marker, discovery or verdict changes. Scoped native checks,
importers, memory and safety, package and check-mode gates, acceptance
and the single final integration suite remain with the coordinator.
