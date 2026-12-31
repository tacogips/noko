# Darwin handoff after integration

## Invariant and scope

One trace has one elected owner, Jobs table, registry, hub, store and
ordered sequence of real calls. Per slot, generation, ticket and child
identity, authority must still hold at each required check. Only exact
durable publication permits queueing, only matching live receipt permits
progress, and only one reservation, issue and immutable winner are
possible. An observed child result and its agreeing tag never change.
The instance writer excludes competitors from locked validation through
Prepare and the transaction's publication or refusal. It releases the
key on return even if the parent writer is still suspended. Failed
persistence or uncertain custody cannot authorize reuse. No observation
may confer authority or advance a suspended operation.

Design only, revising 65dacec2 on the 4169ea26 integration of 69da0cf0
and 60ad6baa. **No verification verdict.** Retain
[base](deskproof.md), [repair](deskproof-repair.md), [settlement](deskproof-handoff-counterexample.md),
[private seams](deskproof-private-seams.md), [transport](deskproof-transport.md)
and [launch ABI](deskproof-launch-abi.md) in full. No model, theorem,
implementation, fixture, inventory, build or gate change here. **Exact
current private replay is blocked.** A smaller witness can establish a
production fact without closing the corresponding incompatible word.

The supplied .riela/incoming/formal-handoff-serving.json describes the
pre-integration changes and open work. dhandoff-check2.log finishes 19
checkout tests including schema tampering, frozen comparison, operands,
selector and a five-row independent-ticket prefix. Its step-zero keyHeld
diagnostic is an intentional edit. dhandoff-steps1.log and dworker-check2.log
report dependency enumeration. None supplies a bound private history with
complete process receipts. formal-transport-freeze2.json covers shared
transport at 3eaf866e, with desklink9.log and dstage17.log concerning that
boundary. Do not transfer those verdicts to the lane. No execution here.

## Where equality fails

Count init as row zero. Preserve both original 12-state physical words,
their minimized pairs, source hashes, old red logs and verdicts under the
settlement design, and the earlier broken_prepare_run step 5 spawn
failure with its prefix and preimage. Frozen schema 2 stays public
historical negative only. The original prediction is Indeterminate at
9, the observation agrees at 10 and the tag changes alone at 11. Current
tests/deskproof/handoff.qnt corrects that classification and stability.
Neither a frozen byte comparison nor that correction proves private replay.

For each current expiry regression start at serial 0 or 2^56−2 and hub 0.
Publish key 1, take successor 1 or 2^56−1 with key 1, allocate ticket 1,
review B Concurrent, enqueue, spawn, enterKey and accept Prepare 1. No
peer or extra turn. These are the required cuts assuming the prefix
actually reaches them.

| Row | Current obligation | Independent production observation |
| --- | --- | --- |
| 7–8 | keyHeld true, durable Intent, then pending Prepared | Flush Intent, witness before-prepare and contention. At Before_File_Sync require exact temporary, still live and locked, no ack. |
| 9 | expiry, stop, Requested, live false, AdmissionInterrupted tag, no result, keyHeld true | Deadline passes while slot_messages is inside slot_write. Child and observer race. A fresh probe can already succeed. Neither request_stop nor show has run in this suspended call. |
| 10 | same held key and pending write, result AdmissionInterrupted | handoff_failure_report requires exact finished child via NOWAIT, complete report and a successful fresh lock acquisition and release. keyHeld must be false here. |
| 11 | broken, keyHeld still true, no successful sync, no visible rename, unblocked Intent, Requested | If reached independently, failed write sets failed and request_stop closes channel. Internal Requested, unchanged public busy Pending, free store, no ack. |
| 12 onward in physical_settlement_retirement_run | exact wait, unblocked, exact reconciliation Refused, Idle retirement | slot_wait drains stopped, reaps, sees failed and calls slot_block. Public blocked Indeterminate. slot_recover immediately returns on failed. No Idle write. |

The contradiction is structural. enterKey sets the bit. Only successful
reserve or exit clears it along these paths. lossWithPrediction,
observeChildFailure and writeWithSettlement preserve it. In
odin/instancehost/run_darwin.odin, visit_reserve returns no effect on
failed Prepare. instances/execution_darwin.odin execution_transact closes
the independently opened directory on return. drive finishes before
the child publishes result and completion. No holder remains in this
fixture. The child's lifetime fd 4, owner app.lock and reconciliation
field locked are three different facts from that directory flock.
The companion already copies the probe to keyHeld. With this mapping
the lock mismatch is possible at 9 and mandatory by 10, including when
broken precedes observation on other words. This is a source deduction.
Record the actual first failure, including any earlier one. Never select
a lucky schedule, cache the last held sample, keep a duplicate, reacquire
for the child, hold its exit, or reinterpret the bit as an outstanding
exchange. A contender can actually win after release.

There is a separate status problem even if the row 9 probe contends.
handoff_project forces stop and Requested from loss, owner/live from
loss and stamp, and both bindings from f.binding. It masks last_ticket
for Full. Those assignments cannot establish physical observations.
At loss the model's requested cancellation may precede any actual
parent stop. Compare the model obligation, stop_request return and
pending.stop, stop_at, s.last, failed, channel, and published snapshot
individually. Keep disk visible (rename before durability) distinct from
Jobs visibility. No extra show to manufacture publication. After a
directory failure named Prepared or Confirmed can coexist with saved
Intent or Prepared. The model's immediate blocked on visible failure
or failed Confirmed/notice need not yet exist in the public view.
Conversely the earlier unrenamed failure blocks at reap. Never clear
failed, bypass slot_recover, restart Jobs, or infer retirement from
recover_record on a detached copy.

**Decision boundary.** There is no adapter-only solution satisfying
both exact histories. Retain all existing assertions and positive
obligations, including the incompatible ones, as open. For separate
review propose an additional physical relation with actual writer
acquisition, refusal/release and publication, in-flight callback,
authority loss, stop request, public publication, failed latch, exact
wait and recovery cuts. Permit release before the loss sample or between
loss and observation, require free by completed early refusal, and
require exclusion until real return on success. Derive competition from
actual ownership and next. Keep the original PreparedReceived implies
keyHeld while Active invariant on the original graph. Simply clearing
the bit on childFailure also breaks that assertion on post-receipt loss.
Add independent release-too-early, held-after-return, premature publication
and failed-slot-reuse violations. Require a word-by-word correspondence
and report nonmatching edges in both directions. A new graph cannot
discharge an old counterexample. Changing the meaning or acceptance of
a field requires explicit contract review. Changing production lock
lifetime, stop timing or failed-slot reuse conflicts with the standalone
controls and is outside scope.

## Next increment for independent approval

Bound the first edit to tests/deskproof/private/desktopjobs/handoff_steps_darwin.odin
and tests/deskproof/replay/handoff/{transport_darwin,replay_darwin,transport_darwin_test}.odin.
Keep the existing entry, link, stage, decoder gates, ordinary tests,
child and product frozen. First capture the two unchanged current
attempts, including any admission failure. Then repair bound admission
below and repeat both against the newly pinned runner before extending
observations. Require exact observations through the two Prepare
prefixes and a separate successful Prepare through Reserved control.
No new state machine or algorithm in this increment. Stop on the first
unsupported operation. Do not consume a suffix after a failed comparison.
Obtain later fault and reap evidence independently through the retained
standalone histories and separately bound controls. They give no missing
row credit. Require fresh review before extending scope.

### Bound admission before any fixture

Apply transport lines 127–168 and launch ABI lines 142–152 in
`replay/handoff/replay_darwin.odin` (paths below relative to
`tests/deskproof`). One launch owns one trace and one immutable identity
through completion. Preserve the following order.

1. At `check_trace` replace the fd 9 GETFD branch (lines 27–36) with
   `#config(DESKPROOF_BOUND, false)`. False retains ordinary direct
   controls without touching launch descriptors or earning bound credit.
   True requires exactly `[runner, "handoff", path]` even for public
   replay. Check before the first effect since `replay/main_darwin.odin`
   loops over paths. Missing, unreadable or malformed fd 9 always fails.
   Neither descriptor presence nor the filename chooses a route.
2. Establish caller custody in the outer bound entry **before** scratch
   allocation, argument rejection, launch or trace reads. Stage's
   `run_history` (transport/stage.py:1207–1246) supplies only 9 for public
   and 9 and 12 for private. Record inherited slots once at entry under
   that closed descriptor set, before any open or reuse (initial fstat
   for cleanup only, EBADF means absent, other uncertainty fails closed).
   Require agreement with the sealed route before effects. Never wait
   for successful bind to account for inherited 12 or probe a slot later.
   Keep 9 through `sealed_plan`. On every exit independently close each
   still-owned descriptor once, including on arena, read, decode, bind,
   route, clock, diagnostics and open failures. Check both closes before
   returning even after an earlier error. Never retry a failed close.
3. Save `link.launch_identity()` for Handoff, read one stable owned
   buffer with `read_bound_trace` (itf_darwin.odin:520 onward), and
   retain it through decode and bind. Preserve the absolute 2..1023
   byte path, regular 0400 single-link owner, stable pins, exact read,
   EOF and checked close, 0 < bytes < max(int), 1..2^32−1 rows including
   init and all smaller limits. For ordinary positive schemas use
   `decode_trace` with bound schema/start, independent init and all
   rows checked, and compare actual count before narrowing. For frozen
   use the existing validator inside bind on those same bytes.
4. Retain the Plan on **both** paths. Currently `replay_bound` (228–246)
   returns early on frozen bind and discards the other returned identity.
   Require successful `link.bind`, successful `link.launch_info(&plan)`
   and exact returned Identity equality with the saved value before
   accepting even a historical comparison or calling replay or open.
   Compare lane, schema, start, rows, nonce, launch, inventory, entry,
   model, trace and build. In transport/link/session_darwin.odin:93–140
   bind rereads 9 and checks selectors and trace. Only the whole identity
   also ties that read to the original SHA-256 of every launch byte
   (frame_darwin.odin:13–19,287–309). Reject any drift without fallback.
5. Route once by validated images. Public has neither companion nor
   worker and never opens a peer. Private requires both the companion
   and pinned sibling noko. Carry the same ownership flag into
   `replay_companion` (249–271). Immediately after `link.open`, even on
   error, relinquish 12 iff `client.projection_consumed` is true.
   Require consumption on success. In session_darwin.odin:632–651 the
   flag changes only after projection validation, before ledger, wire
   and channel setup. Link alone closes after transfer. Follow the
   transfer in replay/owner/replay_darwin.odin:587–596, with earlier
   custody than replay/owner/itf_darwin.odin:109–160. Preserve abort,
   partial log finalization and ordered caller cleanup errors through
   `finish_diagnostics`. Any failed cleanup defeats success.

### Which executions count

Keep transport/stage.py:869–915 and replay/handoff/itf_darwin.odin:305–445,480–517
as independent checks. Require approved inventory and generator inputs
before dispatch. No new predicate or change to assertion order.

* Legacy schema 1 has 38 slot fields and last, start 1 only. Current
  schema 3 has all 54, last, dispatched and four history fields. Require
  exact MODEL and status `ok` for both, on their reviewed public or
  private routes. Current starts 1..4 use (), (0,0), (2^56−2,0), (0,6)
  respectively. Only directed physical_independent_ticket_run gets 4.
  Use the transport length vector by name at seed 12345 for all 69,
  and indices 0..999 at depth 60, exactly 61 states each for starts
  1..3 only. No diagnostic length cap on these inputs.
* Frozen schema 2 has 54, last and dispatched only. Keep ABI selectors
  1..4 public negative only. The existing validator admits just the two
  reviewed violations at starts 2 and 3, exactly 12 rows each. Require
  sealed entry model digest, unambiguous generator source and status
  `violation` (transport/link/entry_darwin.odin:108–151). Preserve each
  11-row good preimage and 12-row failing prefix, Rust directed seed
  12345, separately from both original exhaustive failures and frozen
  safe refutations on step (20000 × 60, seed 42). The reproduction
  baselines with status `ok` are comparison inputs only. Require first
  disagreement at 11 exactly as above. A successful validator or printed
  diagnostic supplies no positive execution.
* Run the bound public serial ceiling (5 rows) and independent-ticket
  (8 rows) controls (handoff.qnt:697–705) and real private exchanges.
  Keep both current regression words whole (rows
  0..11, handoff.qnt:735–749). Separately bind diagnostic prefixes
  through Prepare (0..8), loss (0..9), observation (0..10) and the
  successful Instance control through reserve (0..16, physicallyReserved)
  then Reserved frame (17), following handoff.qnt:672–675,767–783,802–803.
  Keep the five-row ticket prefix separate. Use the approved parent
  digest, field, zero-based occurrence in [0,N) and intended first
  failure for each negative. For failure at i preserve
  i+1 rows and the i-row preimage (none at zero). Never truncate a
  positive, count a parked writer as clean completion or skip an earlier
  failure to reach a later cut.

In `transport_darwin_test.odin` pair unchanged launches with one fault
at a time. Include ordinary controls with incidental fd 9, bound missing
or corrupt 9, extra path, missing or extra 12, changed launch hash with
unchanged selectors and trace, and frozen identity drift. Exercise each
early return above, rejected projection and failure after consumption.
Observe exactly one close per inherited handle, untouched reuse sentinels,
first error plus close failures and zero unauthorized effects. Require
the valid private twin to reach actual init and dispatch via
`exchange_rows` and `handoff_apply` (private/desktopjobs/handoff_steps_darwin.odin:1806 onward),
with real peer and worker evidence at spawn. Public positives must enter
`replay`. Require every comparison and checkpoint and complete terminal
receipts for success. A bound refusal, decoder-only pass, test double
or zero process status alone cannot stand in for either replay.
Retain the checked outer end T + 8000 × (N + 3) + reviewed wait budget
in monotonic ms, with the last 8000 reserved for abort. Bound ordinary
comparisons through checkpoint and close through wait and diagnostics
to 8000 ms each without resets. Preserve both complete streams and
the 65536-byte maximum for companion.json. Timeout gives no verdict.

### Observation work after admission

* Replace the partial Native_Cut evidence on both sides with the
  transport's counted seven groups in order, occurrence, attempted,
  completed, native error and typed payload per cut. Preserve all existing
  fields and comparisons. Use explicit frozen tag tables, lexical
  operation-specific string codes, golden bytes and exact bounds. Reject
  unmapped native values instead of default Idle. Require exact ordered
  deltas, full pre/post images, pins, statuses, lengths and bytes, including
  independent same-cut local comparison for oversized objects. Carry raw
  identity alongside symbolic identity. Validate record checksums, exact
  predecessor, all immutable fields and continuity against spawned wire,
  child and reopened records. No inferred success from two false fault
  flags. Classify unavailable separately from observed zero.
* Sample before each action and after each real cut. Account for
  asynchronous changes with ordered clocked observations. Check fresh
  independent store contention or acquisition/unlock/close at each
  sensitive cut, outside descriptor substitution. Compare actual store
  bytes and selection, callback entry/return and phase, result bytes,
  completion pins, wait status, sync and ack events, channel contents,
  internal and public states even when the abstract comparison fails.
  Preserve the first precise row, field, occurrence, expected and actual
  plus cleanup failures in diagnostics instead of just transport.observation.
  No raw authority in logs. Never derive a result from reserved, notice
  or a requested fault. Decode the complete immutable report and compare
  against the independent prediction. Recompute previous pair, exchange
  and first expected class independently from actual events and separately
  validate the ITF fold. Keep all dispatched duplicates and legal stutters.
* At the synchronous hook serve only the next request. No lookahead,
  poller, wait/reap, competing transaction or second invocation while
  parked. Audit Close, EOF, invalid next and comparison abort at every
  parked cut. A void sync hook returning resumes the writer and an ack
  hook returning may queue. Never silently commit or grant on truncation.
  Capture unavoidable unwind effects separately, fail any unexplained
  progress and leave unavailable cuts open pending reviewed private
  observation or cancellation support. Require one cursor, one reply
  per row, independent checkpoint reads, bounded teardown and exact
  Closed(N,0,0), EOF and zero wait for success.
* Pair every new observation with an unchanged positive and a separately
  bound single-field alteration at the same occurrence and preimage.
  Include free/held inversion, stale sample, pid/birth, phase, callback
  boolean, bytes, public/internal swap, missing or reordered hooks,
  errno, pin, restoration, duplicate receipt and trailing data. Structural
  faults fail before effects. An earlier mismatch gives no mutant credit.

## Real controls and remaining boundaries

**Authority and expiry.** Sample owner_chain evidence via the elected
launch check, exact READY stamp/incarnation, named/open app.lock and
independent contention, observed stamp and monotone time separately.
child_parent_live checks parent pid/birth, binding and deadline during
exchange. child_admission_live also requires current READY. Keep READY
detachment separate from the guarded exclusive same-directory owner
name move. Hold selection outside state, preserve locked inode, prove
loss and callback return before deadline, keep absent through the fresh
send veto, restore without replacement and recheck before unlock.
Record restored authority separately from the historical loss. Check
real loss before and after observation, successful persistence after loss
and zero queue. A pre-send hook alone proves no queue or receipt.

The companion uses handoff_verify and ordinary exchange. Keep the
1000 + 2000 ms fixture and standalone 15000 ms owner-loss duration.
A subsequent elected history must use verify_elected unchanged with
the real owner context, observe and cancel, without starting Jobs.service.
Bracket slot_spawn, bind the returned duration, generation, ticket,
pid/birth, wire and child deadline. For a predeclared long expiry only,
use link.exchange_expiry and link.extend_reply on the decoded current
request with independently validated Wait_Window and one-use entry
ledger. Replace the hook_at + 8000 cap for that authorized wait only,
observe strictly live then expired, bound completion by original deadline
+ 4000 and outer end. No new relative wait. Keep 300000 + 2000 ms literal
outside the 300 s ordinary check, Reload duration 2000, duration range
1..86399000 and invalid neighbors. Preserve handshake 2000, polling 5,
readiness 3000, gates 8000 and reap 4000 ms. Release gates before natural
expiry. Do not extend a child gate to force post-receipt loss.

**Fault attribution.** Retain all physical twins in handoff_darwin_test
and require equivalent staged observations. With activation excluded and
no descriptor churn, calibrate regular success and pipe −1/EINVAL.
Identify the unique new sealed temporary and actual writable candidate
by the complete private-seams checks, including disjoint transport fds.
Revalidate immediately before substitution, save the open description
and flags, capture errno first at After, restore immediately and verify
pin, bytes, flags and offset before workerhost closes. Require exactly
two file events and retained predecessor and temporary for failed file
sync. Distinguish the later predecessor move after successful file sync
and the four-event directory fault with visible replacement. Require
no-fault, duplicate-description success and mismatched candidate refusal
without substitution and intact decoy. Preserve wrong predecessor and
phase. No descriptor scan or restoration over uncertain ownership.
After callbacks and errno alone cannot prove syscall returns. A raw
return witness needs separate review of workerhost/desktop_job_darwin.odin
at the two c_fsync calls. write_all already occurred.

Require false/Starting/0/AdmissionInterrupted with next 1 and no row,
or true/Starting/1/Indeterminate after failed Reserved with next 2 and
one Starting row. Verify no run-1 by ENOENT, receipt progression, mkdir,
Start, issue or journal beyond the authorized prefix. Reread after writer
and sole reap, including explicit exit paths outside handoff_close's
live-pid branch. Check exact exit 1, raw wait 256, unchanged peers,
snapshot, saved and named images, no further sync or ack on recovery.
After successful Prepare receipt, losing authorization before Reserve
can still yield AdmissionInterrupted in visit_reserve even when
child_prepare returned true. physical_loss_after_prepare_receipt_run
expects generic Indeterminate. Preserve both facts and block that match.

## Later increments requiring separate review

**Source and elected admission.** The current dummy Source finishes a
hub action stopped, the offer callback refuses, review uses zero-access
local.preview and the submit path can omit the choice. This cannot
prove consent, a rejected field or child revalidation. Compose outside
desktopjobs to avoid importing its consumers back into it. Use actual
headless Instances Source read, published generation and revision,
hub-owned preview payload, source_desktop_act, desktop_preview,
instance_offer, exact take and start_instance_offer or direct authorize,
desktop_authorize and desktop_owner_select into the same Jobs.launch.
Prove selection and launch counts and wipe/release on all paths.
Keep dismissal, replacement, stale key, invalid payload and equal-argv
mode edits. The real preview publishes the offer before take, consumes
a hub action, and Reload publishes no such offer. A later review row
cannot retroactively supply the earlier plan or ticket. Require a
separately reviewed bound preimage or a separate composed history
where the order differs. No future-row input.

At spawn use owner_darwin.verify_elected and admission_darwin.binding_of
over the copied arguments. Follow child_open and cmd/noko's
desktop_instance_entry through instance_desktop_execute. Compare both
digest pairs, selection, cohort, next, argv, operation, exact ordered
nonempty access rows, input bytes, route, level, grant, stamp and
consent. One substitution per applicable boundary with a valid positive
twin. Require zero selection/launch on Source mismatch and zero downstream
effects on refusal. A refusal earlier than the requested issue cut cannot
prove a late check. Consent outside the wire cannot be observed there.
Keep zero-access literal controls and one exact offline issue. Preserve
2..320 arguments, 524288 bytes including terminators, no embedded NUL.

**Catalog.** Use Flows desktop_launch_darwin's actual active current
nonquarantined selection, launch preparation, grant review, preflight,
send and real run number/root reservation. Freeze independent config,
catalog store and run pins. Retain checked duplicates through release
of the catalog owner and pending copy. Check verify_catalog durable
selection, coordinates, inputs, pair, preview and checked release,
binding_of grant and default_root, socket/lifetime 3/4 and config/store
5/6 with exact environment and no protocol leaks. Require the actual
desktop_catalog_run and desktop_catalog_execute path, held revalidation,
journal callback, Admitted wire, Acknowledged rename and directory sync,
Committed without ack, Finished where sent, exact terminal receipt via
desktop_catalog_receipt and independent cleanup. Change each pin, grant,
coordinate, pair, preview and root separately. Keep quarantined catalog
refusal before dispatch. Reload separately proves replacement selection
and readback, with no invented engine issue.

The staged worker currently reads instance arguments and has no Catalog
branch. stage.py admits only jobs-child as sibling and a single Jobs
overlay. A full CLI worker needs separate approval for a pinned production
CLI recipe or shared production entry reachable by that worker, with
equivalent sealing, offline inputs and isolation. Do not copy private
main code or use wire_seed. child_notice returns on flush and has no
parent persistence receipt. The journal can precede parent failure.
Neither physical_notice word can infer Indeterminate, zero issue or
a callback from that failure. Require real independent evidence or keep
blocked, including if persistence completes after expiry. Never overwrite
a real Committed state with loss.

**Competition and quarantine.** Preserve three slots, separate peer
identity and actual next/session cohort. Build valid persisted peers
with exact pins and live custody. Require same-target Prepared, pending
ack, blocked and incompatible Confirmed Busy before generation exhaustion,
compatible Confirmed only for newly verified Concurrent/Reload. Demonstrate
max u64 on a legal boundary fixture, display cutoff 2^53, targeted and
untargeted recovery, all three unavailable Busy and untargeted
Indeterminate, consumed ticket and refused repeat. Preserve gaps,
stale invalidate, ceiling, wrong-key and duplicate take. For the
independent start (0,6), take key 2 after wrong key 1 and obtain 7
via hub_post_desktop. Filling with tickets 1..3 advances j.last_ticket
and cannot prove the unchanged pre-launch counter. Use independently
recovered occupied slots where realizable. If a real Confirmed peer
already consumes required session 1 or changes the frozen cohort, report
that conflict before launch. Never offset IDs or synthesize peer state.

Use two histories with an independently frozen real competing writer.
Before Intent flush or at the existing before-reserve gate let the
competitor publish first. Require next 2, one matching row and the
original visit_reserve Stale before Prepare. Distinguish child Stale
from parent status. Separately hold prepared-received after true
child_prepare inside visit_reserve. Prove contention on a fresh open
and a real writer attempt with no entry or publication while held.
lock_writer tries 400 times at 5 ms intervals. Distinguish exhausted
Busy from a still-waiting invocation. Release only the normal gate,
verify exactly one reservation, then require stale frozen competition
after acquisition or a separately identified retry. Use event barriers
and sufficient real duration. Keep competing_reserve_run's abstract
post-receipt win open. No temporary unlock.

**After failure.** Keep queued, flushed, received and stale or missing
receipts distinct. Prove malformed frames and fragmented reads over
real sockets with the exact peer, unchanged state or actual stop and
no unauthorized effects. A gate after receipt cannot prove lost delivery.
desktop_queue rejects closed or already sending. Neither can be fabricated
at a healthy pre-send hook. Preserve both queueFailed words as blocked
without a real reachable refusal. A second Reserved after failed Confirmed
cannot cross the closed socket. Keep the entire repeated suffix red.
For stopped buffered Reserved require real bytes buffered before stop,
then stopped receive, durable Confirmed and no queue. A gate before
child_start proves no buffering. Preserve false pre-send hook counts.

Require real wait versus independently reacquired orphan evidence,
wrong birth and lifetime pin, damaged record, busy retry, uncertain wait
and no later signal. Keep both timer children, all original observation
brackets and exact 999/1000/1899/1900 samples, TERM once and KILL only
for the ignoring child. A bracket cannot certify an exact sample.
Keep immutable terminal-before-stop, wrong key Stale, busy Requested,
settled return after reap, repeated late finish and stutter. Healthy
slot_wait can run slot_recover and Idle publication in the same call.
Separate review of desktopjobs/slot_darwin.odin would be needed for
synchronous observation after drain/reap, under the pinned lifetime
lock after synced reread and recover_record, then after Idle save and
publication before close. Preserve call order, early returns, lock
extent and whole-turn controls. No extra recovery call to reconstruct
a prior state. Require exact absence or settled evidence, abandonment
without ID reuse and retained generation. Prepared alone stays blocked.
Fresh owner reacquisition is separate evidence only.

## Coordinator receipts

Keep the private-seams cleanup and gate lists and transport inventories
unchanged. Require independent approval and matching predecessor freezes
including Instances 33, desktopjobs 31 and the exact worker. Bind every
run to checked commit, source and staged manifests, plist, tool versions,
pins, runner, companion, worker, trace digest, schema, route, start,
seed/index, row count and wait ledger. One foreground private case at
a time per history, isolated HOME and XDG, telemetry off. Restore faults,
release gates, close channels, reap once, join activation before freeing
owners and retain uncertain custody. Check short IO, allocations,
closure and cleanup on every path. Preserve original, prefix, last good
preimage, complete command, absolute log paths, companion logs and
report, terminal exits and negative first differences. No partial credit
from missing exits, unresolved cleanup or a diagnostic alone.

Retain all 34 safe conjuncts (handoff.qnt:533–573), tagStable, pairStable, callbackClass,
definedness, all 12 exhaustive obligations, seven original and eight
additional intended violations and six negative-prefix safety checks.
Preserve all four Execution theorems and mutation controls. Keep both
red physical logs, original and corrected regression routes, 69 directed
words / 1081 rows and 1000 × 61 rows for each of init, physicalInit and
physicalSerialInit at seed 12345. Independent ticket is directed only.
Keep full transport totals 209 / 2538 and 12000 / 732000 separately.
Keep the under-10,000 state target open against the historical 64,015
init states. No bound reduction.

Coordinator alone reuses intact identical formal keys including imports,
options, tools and Raven commit, checks ready Veil, simulates and verifies
before dependent edits and retains Rust-first refutations 20000 × 60
seed 42. Two heavy slots globally, 180 seconds per search, no identical
timeout retry, one isolated system-kill retry and only documented
single-model Java fallback after native no verdict with teardown.
Any exact algorithm change requires theorem and proof first. Separately
key current replay and require scoped Odin check/vet, changed and
importer tests with fatal bad memory, allocation controls, applicable
sanitizers, safety, package and check-mode gates. Keep discovery, remaining
formal work, mutations, acceptance and one complete mise run test for
final integration. No gate is closed by this amendment.
