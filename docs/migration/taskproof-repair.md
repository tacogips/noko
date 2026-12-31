# Taskproof repair contract

This extends [taskproof.md](taskproof.md) at `bb8bd1d74dfe97e3338e0030179d1ba467894480`.
It specifies increments for independent review. Acceptance remains open.
The adjudication IDs below refer to the local handoff
`.riela/formal-taskremedy-plan.json`. Paths T, R, L and W below denote
`tests/taskproof`, `tests/taskproof/replay`, `odin/taskreconcile/local` and
`odin/workhost`. No production edit, new authority, exported hook, policy
change, dependency change or gate waiver is authorized.

## Invariants before transitions

* A waiting publication has one authenticated binding and at most one send.
  Recovery observation requires that same current waiting task. An answer
  reserves only. Only fresh independent approval, matching custody and an
  atomic reservation, source and nonce spend permit one successor. Its
  accepted ordinals are an ordered prefix. Final acceptance and receipt are
  indivisible. Reads, loss and reopen confer no right.
* A registered attempt has one duration. Only committed payloads advance
  progress. Sampling preserves valid lower bounds even on knowledge loss.
  Only a successful checkpoint advances the poll. A pin excludes later
  output. Guard settlement needs stopped matching custody, live ownership
  and a cause valid at capture and unwind. Recovery requires independent
  stop proof and excludes pending cancellation. Guard and orphan outcomes
  are disjoint.
* Thresholds quantify over observed gates. Absence, known zero and
  unavailable identity have distinct meanings. Preserve all list, scalar,
  freshness, budget, projection and refusal obligations of the parent.

Keep every original safe conjunct and negative property. For new transition
claims store bounded pre-event facts or independent before/after observations
and assert implications without calling the implementation's transition
helper. Include the old projection in each refinement and check agreement
where its premise holds. Record each corrected false prediction separately.
Do not make a counterexample unreachable by filtering operations or inputs.

## Baseline evidence and disposition

The following paths are relative to `.riela/incoming/`. Rows are zero based.
The copies contain no numeric exit statuses. None is a current receipt.

| Evidence | Observation |
| --- | --- |
| Authority.log and run-113.itf.json | Seed 12345, directed 25/228 reported. Random row 10 reply.disposition expected Observed, actual Refused. The signed report was observed after close, then answered before the later retry. |
| Interrupt.log and idle_run-2.itf.json | Seed 12345, directed row 4 state.expiry expected 100000000, actual 99000000 ns. Row 5 is still required. |
| History.log | Seed 12345, reported 33/185 directed and 1000/61000 random. Preserve this evidence. No new History ITF failure established. |
| vectors.log | Empty. No verdict. |

Original SHA-256 for run-113 is
`f48c94aac36b6c7a9445c7593542250eed8c32b5b76627e5a2587e95669fc7b6`
and for idle_run-2 is
`5c6ce2fa85901d37f073bdc4f8492a096c2e8cf904705f0e25c575cb2d04c811`.
Keep the three `formal-tp-*-align.json` reports with these files. Their
compiler reports, former 17/18-field and maximum-count defects and predicted
later mismatches are distinct from the two recorded divergences.

Archive originals byte-for-byte with baseline producer and consumer
identities, options, logs and seed. Recover missing provenance before
claiming reproduction. Keep the old failing replay and minimized failing
pair as historical negative evidence, separate from positive directories.
Reproduce the original first difference on the original schema before
shrinking. Have the coordinator replay the shortest legal input subsequence
against both oracles and retain a reviewed input-by-input correspondence.
Generate new expected states from the reviewed spec for those exact inputs,
including the entire old streams. A new random run with the same seed need
not choose the same operations. Use directed constructors for retained paths
when necessary. Never patch recorded outputs. Keep minimized confirmed cases
under T/regressions/Authority and T/regressions/Interrupt with separate
versioned inventories, direct discovery reasons and replay obligations.
An unavailable old product stays open.

A1, I1, I5 and H1 are independently justified specification errors. A3 and
I4 need two observations for different boundaries. A2, A4 and I2–I3 have
fixture or observation defects. Some obligations cannot currently be
expressed through the selected interfaces. Those remain blockers below.
Neither recorded difference establishes a production defect.

## Authority increments

### A1. Current recovery

[Successor custody](work-successor-custody.md#writer-and-decision) requires
historical waiting evidence alongside a *different* current scheduled task.
Replaying a waiting result as current after an answer would expose the old
question again. Compare L/work_panel_darwin.odin:114–138,
L/task_run_report_darwin.odin:311–335,401–426 and
L/task_run_successor_inputs_darwin.odin:56. Keep the two readers distinct.

In T/Authority.qnt retain recover in every recovery phase. For a reported
row require verified signature, exact published binding, waiting 3/2 and
matching task columns and payload. Only then return Observed, empty receipt,
projected suspended exit 5 from session and sealed evidence, no additional
send, even after predecessor expiry. An authenticated pending rollback can
publish once before its live deadline, yielding waiting 3/2 and exit 5.
Absent, invalid, expired unpublished or superseded evidence gives
Refused/Pending_Refused without success code. Preserve recovery_run,
invalid_pending_run and close interleavings. Admission/delivery at 90 s
plus 40 s gives predecessor expiry 130 s independently of approval at
100 s plus 30 s. Test the clocks separately.

Append stale_recovery_run with init, configure recovery, suspend signed
commit, answer q, recover signed at 100000000001 ns. Require refusal at
row 4. Repeat at expiry, unsigned and across close. Retain all run-113
rows including denied transfers and repeated retries. Check sealed bytes,
released lease and claim, scheduled 4/2, one reservation, zero spends and
entries, unchanged sink count and ordinary Start Reservation_Pending.
Verify fresh successor source is readable and still requires approval.
Add noStaleRefusal denying the reachable signed post-answer refusal and a
control ignoring current waiting/version that produces Observed there.

### A2. Frozen proposal and clocks

Keep bindings_run-3, all 17 individual substitutions, all 18 input fields
including finalWall, both actor orders and the app selection and prompt
generation guards. Before symbolic projection validate actual frozen store,
host, source, answer, manifest, destination, issuer, instance, ticket, slot,
commitment, nonce, lease, suffix order and visit charges against independently
captured identities. Compare consumed versus cleared slots and token wipe
even on rollback, deadline failure and close. Preserve pure Spent/Grant
versus writer refusal stage and uncertain transfer with or without rows.

**Finding.** R/authority/projection_darwin.odin:79–91 emits symbolic identity
constants even for active slots. R/authority/transfer_darwin.odin:149–156
changes source version for generation. L/task_run_successor_inputs_darwin.odin:107
requires both indexed and JSON predecessor generation one. Admission in
L/task_run_successor_darwin.odin:155 derives two. Keep the version rejection
separately. After freeze perturb only predecessor generation under the
private fixture, test inconsistent copies and consistent wrong generation,
then require writer reread refusal before spend with no further durable
delta. Independently refuse delivered-owner substitution 3 and deliver
genuine 2 once. Prove that every admissible frozen source uniquely determines
generation 2, every committed destination matches it and no changed
generation can enter. Keep the independent proposal substitution open
until a reviewed refinement discharges it or a real binding exists.
A different source revision cannot witness that substitution.

Exercise actual preparation, explicit decider, slot and commit gate in W.
Check issue−1 ns, issue, expiry−1 ns, equality, negative elapsed,
window−1 ns and window at prompt and commit, final wall regression and
expiry, consumed rollback retry and fresh reapproval. Preserve
taskproof_expired_slot_consumed exactly, including lock release. Use exact
tick boundaries in Quint and controlled backdating for real tick tests.
W/successor_darwin.odin:123–133 derives min(TTL,30 s) from policy.
The driver's DEFAULT_TTL proposal with a short expiry only tests a shorter
deadline. Keep that probe and add an independently configured legal 10 s
lease with valid heartbeat and matching request, alongside 40 s. Measure
actual registered expiry separately from the 10/30 s approval window.
Never change TTL mid-attempt or extend approval on retry.

### A3. Prefix and publication

Publication is terminal custody after confirmed stop. A running prefix
must still permit the next authorized step. Preserve db.registration as
the original abstract milestone including publishing for the saved prefix,
noCursor and publishing_reopen_run. Add rawRegistration from the exact
workflow evidence row, independently of execution count. Check the relation
against ordered rows, witness and cursor at each cut. For a two-step suffix
the prefix milestone with zero receipts includes raw delivered, then stopped
at confirmed stop, then publishing after begin-publication. Require the
corresponding cut evidence for each. Preserve queued and settled separately.

* After next require raw delivered, Running, [next], cursor 4 pointing to
  last, active claim and zero receipts. Expire/reopen here and deny save.
* In a sibling take confirmed stop and real publication, abort final receipt
  as in R/authority/execute_darwin.odin:101–129. Compare the raw marker
  explicitly before excluding it from the remaining image comparison.
  Only publishing may persist as a delta from the saved prefix. Check all
  rows, counters, witness and claim. Expire/reopen here too with no writes.
* Under live authority retry a proven rollback once. Commit last, witness,
  succeeded 6/4, one receipt and exact releases together. Preserve cursor_run,
  wrong order, duplicate, predecessor, non-Compose, stale owner, race,
  queued, expiry and both uncertainty cuts. Check actual writer refusals
  separately from adapter rejection of an unrepresentable ordinal.

Append raw_prefix_run and publication_cut_run with noRawPrefix and
noPublicationCut denying their respective reachable cuts. Reject a mutant
moving the physical marker to the intermediate save. Never infer it from
row count as in R/authority/projection_darwin.odin:53–67.

### A4. Entry and delivery

Keep direct writer probes. Pair them by case, actor, attempt, ticket and
ordinal with actual task_run_host_dispatch, task_run_job_wait, execution
observer and invocation callback transcripts. Separate successful receipt
sends, failed callbacks, reads and committed receipts. Require measured
entry and send counts at the corresponding rows. Replay-local increments
in execute_darwin.odin and replay_darwin.odin cannot discharge them.
Retain independent catalog barriers and process cuts. Live [next] produces
effect 7 and one send. Lost acknowledgement after [next,last] leaves one
receipt, zero sends and unchanged rows through both observations.

**Blocked.** L/task_run_successor_receipt_darwin.odin returns a verified
read. The settlement readback and W/invocation_darwin.odin initial delivery
do not supply a resend on later observation. Preserve RESEND_BLOCKER and
lost_ack_run-19 row 8 host.sinks 0 → 1 until a reviewed production mutation
at a real observation-to-delivery boundary demonstrates it. Do not add
delivery, count a read, duplicate initial delivery or mutate the consumer.

## Interrupt increments

### I1. Fixed duration

[Guard semantics](task-run-guards.md) distinguish custody from progress.
The task authorizes one lease duration, so adding an extra millisecond
changes authority. Bind duration at admission, 50 ms in clock and 100 ms
otherwise. Keep hard limits independent. For each successful queued or
delivered renewal and each successful delivery require expiry equal to
supplied instant plus registered duration, with checked arithmetic.
Refusal preserves the image. Neither refresh advances anchors or ordinal.
See L/task_run_darwin.odin:275–294 and L/task_run_custody_darwin.odin:339–357.

Keep idle_run-2, progress_run-4 and both regression runs 5/6. Delivery at
zero then renewal at 49 yields exactly 99 ms at row 4. First eligible idle
sample at 50 still interrupts. Renewal at initial 50 or renewed 99 gives
Lease_Lost. Reject TTL 51. Append queued_refresh_run and renewed_equal_run.
Queued renewal at 49 gives 99, delivery at supplied zero gives 50 again,
delivery at 49 in a sibling gives 99. Probe equality after each. Include
these choices in step. Add noFixedRenewal and noDeliveryRefresh denying
the successful exact deadlines. Kill off-by-one, preserve-old-expiry and
heartbeat-as-progress variants independently.

### I2–I3. Host, writer and lower bounds

Sampling can happen between checks. A skipped check cannot establish lease
validity. A regressed clock cannot invalidate earlier evidence or certify
an exact duration. Keep these observations separate in T/Interrupt.qnt
and compare them on every input, including failed attempts.

1. Feed wall and tick independently through the actual W/guard_darwin.odin
   guard start and task_run_guard_check on an admitted delivered run.
   Record last readings, sticky per-clock validity, raw elapsed and idle,
   anchors, poll fields, invocation count, interrupted, failure and stop.
   Sample first for active unblocked polls. Check if unpolled, either clock
   invalid or maximum floored delta since successful poll reaches interval.
   Zero defaults to 10 ms and hard wall caps interval at 10. Force entry,
   return and record checks. Observe selector_stop signal, heartbeat and
   ownership separately. A failed writer never completes a poll.
2. Keep explicit run_guard_checkpoint probes for queued, lost, expired
   and forced writes. Distinguish requested operation, actual writer
   invocation, typed result and committed delta. In particular poll 49 then
   unrenewed 50 can skip in the sampler while the forced writer refuses
   Lease_Lost. Compare selector separately. Preserve the old lease-first
   refusal on the explicit probe. Keep sampled host fields distinct from
   last confirmed fields when the writer fails. Never continue a failed
   host as though it had succeeded.
3. Use W/taskproof_darwin_test.odin as the package-private integration.
   Share only strict typed trace data via a test-only leaf under R/guardtrace
   with no workhost import. Drive from inputs and previous actual data.
   For each trace emit a private ordered host transcript bound to input
   digest, revision, mode, trace and row. The external consumer joins it
   one-to-one and checks actual fields alongside its independent writer
   fixture. Require it in one and traces modes, including isolated mutant
   runs with the corresponding build. Reject stale, duplicate, missing,
   extra or reordered observations. Never import the host test package
   into production, copy the monitor or supply expected readings as results.
   Keep synchronous test storage live through all callbacks. Use the
   mandatory Phase 2 protocol below for every Interrupt invocation.
4. **Finding.** L/task_guard_darwin.odin:164–217 reads owner.clock on
   writer entry and again for final lease validation. A scripted counting
   clock scoped solely to guard_check can distinguish zero reads, early
   refusal and a completed two-read path in uncontended fixtures. Record
   both samples and correlate against returned status, poll change and
   fresh SQL. Do not count each read as a writer call. Prove this mapping
   for each path used, including retry classification, or keep call-count
   coverage open pending separate observation review.
5. After progress at 49, sample 50 gives elapsed 50, idle 1, poll 49.
   Nested child at 49 then 51 gives root ordinal 1, idle 2, poll 49.
   Keep progress_run-4 row 6, nested_run-7 row 5 and random run-0 row 6.
   Probe 58.999999 versus 59 from poll 49 with either clock advancing.
   Without progress, poll 49 then sample 50 alone cannot pin until due or
   forced. First eligible local sample at 50 pins. Unmonitored idle never
   pins. Append poll_skip_run and poll_due_run and refute noSkippedPoll
   and noDuePoll on the distinct observations.
6. Preserve wall_regresses_run-5 and tick_regresses_run-6 row 6. After
   49/49 use (48,49.999999) ms and its inverse. Only the regressing clock
   loses soundness. Knowledge stays false and polling is forced. Raw elapsed
   and idle retain 49. For stored elapsed 50 require effective elapsed 50,
   idle 49, unknown. Keep the existing host 49 ms blocked-clearance case.
   Also cover a smaller stored bound, a larger valid live bound and hard
   equality despite unknown. Refute noStoredDominance on the merged case.

**Blocked composition.** L/task_guard_darwin.odin:123–141 merges each
count by maximum and conjunction of known bits against elapsed from its
own persisted anchor. The returned observation contains the raw sample.
A writer instant 50 with both anchors zero raises idle too. Terminal
policyWallUsage is unavailable as a free live input. Preserve stored in
the model. Before claiming equivalence require a reviewed real source for
independent elapsed or a proof composing the host sample with the exact
production merge used by assessment. State the theorem for arbitrary
measured and persisted pairs, independently for elapsed and idle, and
prove retained bounds and hard-threshold implication even when unknown.
Test that helper at its owning package and actual persisted anchors in
SQLite under separate scope review. No fabricated pin cause, zeroed stored
field, injected expected sample or inferred assessment from raw data.
Neither these private helper tests nor production factoring is authorized
by this increment. Missing evidence fails the affected rows.

### I4. Late event

A host latch stops execution before a write. A direct adverse write must
still be safe. Preserve noLate and Interrupted for the host event, and
require an independent typed writer observation on the same event.
Keep reply.disposition as the first compared writer disposition on late,
the original host refusal in reply.refusal for the live latch, and add
explicit host status and writer refusal fields. Assert both projections
and lease-before-cancellation precedence. Never translate writer errors
into Interrupted. Pin at 50, late at 51 in late_run-8 row 5 must block
host output and refuse live delivered run_record with
Guard_Evidence_Unavailable. After stop, guarded_begin requires delivered
and returns Lease_Lost. Append stopped_late_run, exercise both in step,
refute noLiveLateRefusal and noStoppedLateRefusal. Require unchanged full
image and zero accepted output. Keep Not_Terminal without a result,
Registration_Unverified before stop, all six substitutions (ordinal,
session, attempt, fence, pin, prefix), backwards time, valid stalled
settlement and idle overtaken by hard at 51. Keep rollback, lost reply,
two reopens, warnings across progress, report-only completion and every
action crossed with both escalation flags.

**Blocked mutation.** Preserve accept-late-output and its exact row 5
Refused → Checked prediction. L/task_run_darwin.odin:403 still requires
advance_run_policy_progress for active nonempty output, whose SQL also
checks absence of policyInterrupt. A second refusal or store error kills
nothing. Separately review a single isolated semantic replacement of the
complete record path for that payload. Require actual accepted execution
and payload after the predicted difference. Retain the original control
and leave it open if unreachable. Never disable production checks.

### I5. Reconciliation

Credential withdrawal and scan establish neither termination nor permission
to discard cancellation. Follow the orphan rule in
odin/taskcommand/run_custody.odin:128–134 and the cancellation priority in
odin/taskreconcile/decide.odin. Keep reconcile enabled after loss. Require
exact registered binding, strict expiry,
verified running unsuspended root, no outcome, no uncertain publication,
no successor indication and no pending cancellation. Require either matching
stopped custody or delivered foreground with verified absent process,
verified in-process tree and committed prefix. Use actual process evidence
from an owned reaped fixture for absence. Unknown process status fails
closed. Test removal of each prerequisite independently including expiry
equality. Preserve cancellation both before and after stop under ownership.

Keep **one** Quint action and one post-state per `reconcile`. Preserve
the race branch, ownsAttempt and lost guard, and the existing input with
no operands in R/inputs_darwin.odin. Add two records to Reply after the
existing fields. Record scan time, completion, count, exact owner match
and unchanged durable image in `scan`. Record invocation, disposition,
refusal and committed fence delta in `applyResult`. Use canonical inactive
records on every other operation. Keep disposition and refusal equal to
the apply result on these reconciliation paths. No new scan or apply op,
interleaving, extra row or assumption of a single database transaction.

In R/interrupt/drive_darwin.odin derive the instant from the last actual
expiry plus 2 ms with checked arithmetic. Read the image before and after
local.scan. Require success, exactly the admitted session and no change
before passing those IDs and the same instant to local.apply once. Fail
the row on scan error, unexpected discovery or unreadable evidence.
Compare both records, the typed reply, fresh state and full durable delta.
Assert independently that refusal preserves the entire pre-state and
success alone advances version and fence once. Keep the expiry equality
probe separate from these strictly expired paths. Keep the old Fenced
assertions in baseline evidence and require their ownerLoss, zero
publications and safe assertions on the positive siblings as well.

* loss_before_progress_run-31 row 6 (7 rows) keeps lose, progress Lease_Lost,
  scan at expiry + 2 ms and apply. Live delivered without proof gives
  Refused/Registration_Unverified, active custody and pending result intact.
  Include queued, latched and still-present with prefix.
* owner_loss_run-33 row 9 (11 rows, reopen at 10) and the retained input
  stream of random run-1 row 17 retain stopped pin,
  pending cancellation, loss and settlement Lease_Lost. Apply refuses
  Cancellation_Pending. Reopen preserves the whole image. Neither denial
  publishes an outcome or ownerLoss.
* Append stopped_fence_run without cancellation and absent_fence_run
  for proven delivered absence. Require one fence to 3/2, fenced lease,
  released claim, ownerLoss only, zero guard outcomes or stops, inert reopen.
  Add noUnverifiedRefusal, noCancelledRefusal, noStoppedFence and
  noAbsentFence denying the four distinct reachable results. Preserve the
  old unconditional predictions as historical discrepancies. Successful
  siblings retain the positive fencing obligation.

## H1. Accounting theorem before helper change

For arbitrary phase, prior count, prior and current judgments, gate and
optional limits, let rows be convergenceRows and s be ledgerFold from
emptyRounds. Require these theorems in T/Accounting.lean before changing
the helper or native reader.

* s.visits equals cap of the length of projection gate rows, hence is
  positive iff that projection is nonempty. Use history_exact and induction
  over recordRound including saturation.
* If convergenceMissing phase count true rows is false and projection gate
  rows is empty, convergence phase count true prior current gate visits
  rounds equals (false,false,false) for all limits.
* On available history a repeated violation holds iff rounds is enabled,
  visits observed, the run is complete or has a later known identity, and
  s.rounds ≥ limit. Visit violation remains strictly above its enabled limit.
  Preserve missing on incomplete identity with rounds enabled, global
  unavailable history and only_first_candidate_empty.

The fold identity is not a judgment. Inventing a gate for each query
would let adding an unused gate exhaust a first attempt. History.qnt:69–74
and odin/taskcommand/run_policy.odin:279–287,352–360 independently range
over visited gates. Guard the Lean round predicate by positive visits.
Preserve all prior theorems including resets, candidate_budget, freshness
and projection. No History or native policy change.

Add closed tag 3 vectors for first Candidate count 0 empty querying g
at rounds zero (old false,true,false becomes false,false,false), only
accepted h querying g (all false), accepted g at zero (false,true,false),
unknown-only g (false,false,true), unknown,A,A at two (false,true,true),
acceptance reset and empty rerun, Report and Human (missing). Disable
visit limit for these triples. Keep all IDs and ordered raw outputs.
**Finding.** R/accounting/history.odin:190–212 reads global missing from
assess_run while the theorem returns gate-local missing on available
history. Include unknown h with absent g as a distinct test. Compare local
flags using isolated gate evidence with explicit empty projection handling,
and independently assert global missing from the full assessment. Do not
turn filtered emptiness into missing history. Preserve scalar_visits_run-22,
scalar_rounds_run-23, R/history/scalar_rounds_maximum.itf.json, all maximum
comparisons and both decimal corruption controls.

## Mandatory Phase 2 Interrupt protocol

This adds prerequisites to the parent Phase 2 commands. Retain every
original argv, including `one MODEL FILE`, `traces MODEL DIRECTED_DIR RANDOM_DIR`
and both controls subcommands. Only Interrupt requires a paired emitter.
Keep the original workhost test build, exact count-one expired-slot run
and unfiltered suite with complete terminal checks, all with the protocol
environment unset. In W/taskproof_darwin_test.odin compile an additional
test named `workhost.taskproof_emit_interrupt` only when the test-only
`TASKPROOF_EMITTER` define is true (default false). Never replace or
conditionally skip an existing test. Build this second binary once per
selected mode with the parent vet flags. For clean work set source to
`odin/workhost` and emitter to `$out/emitter-$mode`.

```sh
odin build "$source" -build-mode:test $vet -vet-packages:workhost -o:"$mode" \
  -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_LOG_STATE_CHANGES=true \
  -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:TASKPROOF_EMITTER=true -out:"$emitter"
```

For each Interrupt command the coordinator creates a fresh absolute
mode-0700 directory D under private .raven evidence outside all corpora
and stores. Use umask 077. Pass exactly one additional environment variable
`TASKPROOF_JOIN_DIR` to each child of this pair, scoped to that command.
The coordinator writes D/request.json exclusively. It is a closed JSON
object with version (integer 1), invocation (fresh unique directory
basename), revision (full checked commit), mode (selected check mode),
variant (clean or SHA-256 of the unique mutation diff), emitterSha256,
replaySha256 and argv (exact string array after the replay executable).
Resolve relative paths from the same checkout root in both children
without rewriting argv or diagnostic paths. Digests are lowercase hex. Bind these fields
to the current build receipts and approved input manifest independently
before launch. No grants, expected results or fixture state in the request.

Run the first line once per pair, then exactly the matching replay line.
Use the same procedure for each named case, reviewed regression and the
whole corpus. Historical reproduction retains its original binary and
interface separately.

```sh
TASKPROOF_JOIN_DIR="$D" "$emitter" -tests:workhost.taskproof_emit_interrupt
TASKPROOF_JOIN_DIR="$D" "$bin" one Interrupt "$trace"
TASKPROOF_JOIN_DIR="$D" "$bin" traces Interrupt "$directed" "$random"
```

Require emitter exit 0 and apply tests/native_tests.py `exact` to the
single named result and complete combined test output. Keep child logs
outside D. No replay after emitter failure. The emitter checks its own
binary digest and request, requiring only request.json present. Share
Interrupt input validation and inventory via R/guardtrace, imported only
by tests and replay. Both readers independently preflight the entire
selection before fixture work, retaining validated bytes. For one use the
single file. For traces process all directed products in existing sorted
order followed by all sorted random products. Start independent host
storage per trace. Supply only decoded inputs to the real host fixture.
Record actual responses including refusals without judging expected
semantics in the emitter. Infrastructure failures fail the test.

Write D/host.jsonl exclusively with one ordered record per trace containing
requestSha256 (exact request bytes), stream (one, directed or random),
zero-based stream index, absolute path, ITF byte SHA-256 and rows. Each
row includes its zero-based index, op and the typed I2–I4 observations
from init onward, with explicit inactive values when no host call occurs.
Check all writes, sync and close before publishing D/complete.json last
with requestSha256, hostSha256 (exact JSONL bytes), trace and row counts.
Freeze the closed field schema before Stage 2a. The coordinator validates
both digests, counts and binary identities against its own records.

R/main.odin requires exactly these three regular files in D (no symlinks
or hard links),
the matching invocation, actual argv and replay binary digest, intact
completion and exact ordered bijection against its preflighted products
and rows before opening writer fixtures. Reject malformed, missing,
partial, duplicate, reordered, stale, substituted or extra data with exit
2. Test each rejection in both modes, including a missing environment
variable, wrong build and reuse across pairs. Never search for a fallback.
After validation and before dispatch exclusively create D/consumed with
the request digest, checking write and close. A second reader must fail
even if both preflighted concurrently. Retain the marker on mismatch.
Consume the validated bytes once. Compare actual semantics in R/interrupt
in the original first-difference order, retaining exit 1 for mismatch and
0 only for complete agreement. Keep host observations independent of
writer inputs. A valid transcript alone establishes no semantic verdict.

### Stage 3 pairing

T/controls.py owns the same orchestration inside require_clean and
run_mutation for **every** Interrupt witness. Resolve the clean emitter
from the approved out and mode above. Take the checked revision and clean
binary identities from the coordinator's current build receipts under out,
binding them to the accepted Phase 1 manifest by input digest. Require
the clean pair first.
After mutant_tree verifies the sole production diff, retain the parent
mutant replay build and also run the emitter build above with source
`$tree/odin/workhost` and emitter `$tree/emitter` in the same mode. Both
must resolve the copied Odin hierarchy, R/guardtrace and schema files.
Require both builds to exit 0. Pair this emitter only with `$tree/mutant`
on the identical witness digest in a new D under that case's evidence.
Never reuse a clean transcript or clean host for a mutant.

Extend run_child to inject the pair variable explicitly into its isolated
child environment and capture the selected emitter's merged output for
the exact test verdict. Preserve separate stdout/stderr and exact diagnostic
checks for replay. Record each build, emission and replay separately,
including request and transcript hashes and final statuses. Keep the
late_run-8 row 5 and idle_fail_true_run-13 row 6 predictions verbatim.
An earlier host difference, failed emitter, invalid join or unrelated
exit cannot kill a mutant. Continue the full inventory and fail it on
any missing or unsuccessful obligation.

## Exclusive ownership and acceptance order

Each row is one exclusive write set for a future reviewed assignment.
Parallel work is permitted only within a stage on disjoint sets. Freeze
the shared schema and observation contract before parallel consumers.
No implementation owner approves their own change. A failed increment
keeps its evidence and blocks dependent work only.

| Stage | Owner | Write set and handoff |
| --- | --- | --- |
| 1 | Authority specification | T/Authority.qnt and T/regressions/Authority only. A1–A3, predicates, witnesses and historical pairs. |
| 1 | Interrupt specification | T/Interrupt.qnt and T/regressions/Interrupt only. I1–I5, projections, predicates, witnesses and historical pairs. |
| 1 | Accounting | T/Accounting.lean then T/vectors.py only. H1 theorem, table, exact CASE_IDS and export. |
| 2a | Shared replay | R/main.odin, R/{corpus,inputs,schema,preflight}_darwin.odin, R/main_darwin_test.odin and R/guardtrace only. Own all shared wire, inventory and transcript changes. |
| 2b | Signed replay | R/authority only. A1–A4 transactional probes, independent projections, dispatch and observations. |
| 2b | Guard replay | R/interrupt only. I1–I5 writer, transcript comparison and reconcile fixtures. |
| 2b | Host integration | W/taskproof_darwin_test.odin only. One owner for private sampling and approval tests. |
| 2b | Vector consumer | R/accounting only, including wire.odin and history.odin. No policy or History edits. |
| 3 | Controls | T/controls.py only after separate mutation review. Keep every current prediction. |
| 4 | Discovery | Separate gate-owner review for tests/task_command/check.py and raven.json only. No wiring in the repair increments. |

**Finding.** R/corpus_darwin.odin pins declaration order and exact lengths,
R/inputs_darwin.odin enumerates clocks by operation, R/schema_darwin.odin
pins nested fields and R/main.odin preserves preflighted bytes. Append
witnesses after existing declarations. Keep original indices and lengths.
Add only reviewed per-operation values such as renewal 99000000 ns and
sample 58999999/59000000 ns. Keep the 61-row ceiling, canonical inactive
fields, exact widths, source, sorted names and whole-directory preflight.
Reject malformed new fields, unsupported combinations, truncation and
unexpected files before any side effects. Keep host products outside ITF
directories. Use a private per-invocation transcript directory selected
by the coordinator, with no authority inputs. Fail closed on a missing
required join. Review new test-only import edges and the transcript
protocol before stage 2a. No reverse production dependency.

1. Review semantic changes and new obligations first. For each increment
   amend the model or state and prove the theorem first. Independently
   review the actual amendment, old/new path correspondence, projections
   and inventory. Require coordinator acceptance of current scoped formal
   results before **any** dependent Odin edit. If a refinement cannot be
   proved, retain the old requirement and report the gap. Do not repair an
   unsupported observation by editing an expectation.
2. Use the exact [phase 1 commands](taskproof.md#phase-1-commands) through
   the coordinator's formal wrapper, including proof and same-digest
   decimal export, check, directed tests, simulation then exhaustive safe
   with definedness and separate Rust-first refutations. Require noFirst,
   noPrior, noSolo, noRound, noOrder, noRepeat, noLast, noIdle, noLate,
   noAction, noCut, noRecovery, noGate, noTransfer, noCursor, noLostAck,
   noCross, noRoot and every new denial above individually with its intended
   witness. Keep the under-10,000-state target per module, two identities,
   all original bounds including 256/257 and the full 8192 visit matrix,
   all human rerun and stale evidence cases. Split independent branches
   if necessary without capping search or dropping choices.
3. Reuse only intact successful receipts keyed by source, transitive inputs,
   options, tools and Raven commit. Confirm shared Veil readiness without
   altering it. Keep two heavy jobs globally, long last, 180 s per search.
   Timeout means no verdict and no repeat. Retry a system kill once alone.
   Missing engine stays open. Only a single named native no-verdict case
   may use Java with recorded reason and immediate teardown. Preserve
   both verdict histories. Keep exact revision, redacted argv, digests,
   engine, bounds, state counts, seed, mode, final numeric exit, complete
   log path and cleanup per child. An incomplete log cannot pass.
4. Follow [phase 2 commands](taskproof.md#phase-2-commands) with the
   mandatory Interrupt pairing above on isolated
   Darwin fixtures. Use check alone for vetting, changed package tests,
   shared importers, full workhost and replay package tests with fatal
   bad-memory and named terminal counts. Keep all align-report tests,
   including stale human, positive sink, expiry and both clock regressions.
   Use the configured modes, none by default and speed only for release.
   Preserve safety, package boundaries, allocation failure, sanitizer and
   cleanup gates. Resolve the build root before changing HOME. Use private
   scratch and synthetic offline stores, keep generated products under
   .raven. Copy escaping borrows, check growth and conversions, close
   SQLite handles with errors checked, wipe grants, synchronize callbacks,
   drain and join before release. No sleeps for timing assertions.
5. Run one on each retained regression and affected named case first,
   then vectors and traces with the current consumer. Preserve full
   R/authority/trace_darwin.odin and R/interrupt/trace_darwin.odin row
   comparisons from init, typed refusals, ordered output and fresh durable
   images, including repeated reopen. Require original 25 Authority,
   34 Interrupt and 33 History directed cases plus exact reviewed additions,
   1000 × 60 seed 12345 per model, all rows. Keep command/run 50 × 30 at
   12345 and 5162887, custody 50 × 40 at 5162887, process, catalog,
   task-enforcement and native-completion gates. Formal success never
   substitutes for current replay.
6. Preserve both vector controls and every original mutant. Add reversed
   judgment order on order_run-9 and reverse_run-10 independently of
   repeated-judgment collapse and suffix reversal. Before running any
   new mutation freeze its unique production replacement, clean witness,
   first row, field and values after reviewing comparator order. Require
   clean and isolated build exit 0, mutant exit 1 with that precise
   difference and semantic effect. Keep changed-digit exit 1 and missing-ID
   exit 2. No credit for crash, unrelated mismatch or survival. Unresolved
   late and resend predictions keep the inventory failing.
7. The root inventory exists here. Neither it nor tests/task_command/check.py
   currently names taskproof explicitly. Require the parent contract's
   exact direct entries, every regression and new leaf covered, actual
   additive invocation in verify:task-command-parity and current discovery
   with no overlap or uncovered part. Preserve starter and bootstrap gates.
   Independent review reads complete logs first. Only final integration
   runs the complete suite once on the accepted revision. All verification,
   integration and unresolved observation obligations remain open here.

Acceptance requires complete execution of every authoritative parent and
additive check in every required mode, subject to the identical-input
receipt rule above. Reconcile expected commands, witnesses, rows, named
tests and controls against actual completed receipts individually. A
failure may block dependents but must never silently drop independent
checks from the inventory. Missing, skipped, truncated or blocked work
keeps the gate open even if an enclosing command exits zero.
