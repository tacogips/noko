# Handoff failure after child settlement

**Invariant first.** For a given slot generation and ticket, observing a child
failure publishes exactly one result. From that edge onward both the result
and its agreeing failure tag are immutable, including across persistence
failure, stop, reap, recovery and retirement. Keep the entire approved
`safe`, in particular handoff.qnt:514

    s.childResult != "None" implies (s.physical and s.childResult == s.childFailure)

Also check stability across edges independently. Equality within each state
alone permits changing both fields together. A failed Prepare callback
returns AdmissionInterrupted before Reserve. A failed Reserved callback
returns Indeterminate after Reserve. Neither parent stop nor the run's
terminal winner is that callback result.

**Decision.** The physical amendment has a transition defect and an earlier
classification defect. The supplied histories do not demonstrate a product
overwrite. Preserve the red verdicts. Keep the correction open for independent
review and coordinator verification. No production change is justified by
these traces.

## Evidence to retain

Source is `tests/deskproof/handoff.qnt` at
`72146dd66be9378bb6cb493f31a859031ec2321f` (revision named by
`desk-handoff5.log`), Git blob `296553887b78aaad43c5891d7b3cad9ecacd8aa3`,
SHA-256 `ed27bf72e85afb9c59b46d8d9ff7d5b3aff03425ee8deb30b6b611aab0cb3324`.
The inspected checkout `9c7e4ecbfbd50208b02f0eb8510fea5d5402044f` has
identical model bytes. Both revisions pin Raven at
`9fb5bc05a5e8e5299daec843e15e59b1f72c0258`. The pin alone does not
identify a running binary.

Preserve these supplied files verbatim under the coordinator's evidence
policy. Paths are relative to this checkout. SHA-256 identifies each log.

| Path | Reported observation | SHA-256 |
| --- | --- | --- |
| `.riela/incoming/deskvfy-handoff6.log` | init, Veil holds safe, 64,015 states | `1a1764f228131f4c5b29d1b8e02202c9326da65b3e76cad8b92d1a06a0804fbf` |
| `.riela/incoming/deskvfy-handoff6physicalInit.log` | physicalInit, Veil violates safe, 12 states | `897d931a06be623a6d6cff755c10382769599667dfea52508d8f53769df11588` |
| `.riela/incoming/deskvfy-handoff6physicalSerialInit.log` | physicalSerialInit, Veil violates safe, 12 states | `ceba246e200731dd4ef4345bda5053cb6918a5327d801fbec07deb86851aa02f` |
| `.riela/incoming/desk-handoff5.log` | directed and three sampled runs, no sampled violation | `31347ba93e66a1cc5b98686b1e5c3ec7c0e343a3f6fef01c959fd582633e79e0` |
| `.riela/incoming/deskref-handoff6.log` | three named violations and four safe violations under controls | `565f5eaed9b680baa1098a5b3b59a775f828df8f6180d5dca4278147ca85b8fc` |

The verification text does not embed the process exits or complete run
keys. Join to the original manifests before crediting any gate. No exits
inferred here. Twelve is witness length including initialization. The
original init never sets physical, so observation is unreachable and the
new implication vacuous there. Neither that exhaustive result nor the
sampled histories discharge either physical obligation.

## First bad edge

In both logs state 0 starts with hub 0 and serial 0 or 72057594037927934.
States 1–3 publish successor with key 1, take exactly serial 1 or
72057594037927935 with key 1, and allocate **ticket 1**. States 4–7 review
B Concurrent, launch into Enqueued, spawn with durable Intent and enter
the key. Peer is None. All rows dispatch. In both histories the suffix is

| State | Event and result | pending | childFailure | childResult | status |
| --- | --- | --- | --- | --- | --- |
| 8 | frame Prepare 1 → Prepared | Prepared | None | None | Pending |
| 9 | loss expiry → Interrupted | Prepared | Indeterminate | None | Requested |
| 10 | childFailure → Indeterminate | Prepared | Indeterminate | Indeterminate | Requested |
| 11 | persist broken → Requested | None | AdmissionInterrupted | Indeterminate | Requested |

At 9 live goes false and stop true. At 10 the sole observation copies the
tag. At 11 lines 206–224 still accept the pending write with the exact
durable predecessor despite stop. The broken arm recomputes failure from
Prepared and overwrites just the tag. The sixth conjunct, line 514, first
fails here. The first five still hold (no premature ack, offer and key both
zero, active pid and birth 1, unreaped, invisible). No other conjunct fails.
Disk and durable remain Intent, no file sync, ack, Reserve, mkdir, Start or
issue, keyHeld true, blocked false. State 9 already mispredicts the failed
callback in this schedule. State 10 is internally consistent but would
compare incorrectly to the actual child.

At `10f95d9e` loss, queue failure and broken writes assigned childResult
directly, so the later write could silently change it. `42bc34ea` separated
the ceiling start. `049be904` split prediction from observation and added
the equality check while retaining the competing assignments. `72146dd6`
separated file sync from rename. Neither witness needs file sync. The
earlier abstract status in broken_prepare_run and broken_reserved_run,
the independent physical observations and the settlement rules in
[deskproof](deskproof.md) and [its repair](deskproof-repair.md) all stand.

## Exhausting the orders

Only write(broken), queueFailed and loss produce a tag. All set stop.
Only observeChildFailure sets the result, once, while Active. Therefore
loss cannot follow any producer, queueFailed requires canSend and cannot
follow one either. Only a broken write can change a settled prediction.
Inspect pending at the producer and every way to make it nonempty later.

* With Prepared pending, owner loss and expiry each predict Indeterminate
  in the old graph, in either Instance or Concurrent. The failing order is
  accepted Prepare, loss, observation, broken write. Insert fileSync and
  rename in order anywhere after acceptance before failure, including
  across loss or observation, or omit either suffix. All three failure
  cuts diverge. Wrong-predecessor probes, competing blocked attempts,
  stale operations, stop, signals and running waits can interpose without
  changing the argument. Exit requires pending cleared. Socket loss needs
  an ack, impossible here.
* If broken comes between loss and observation the old prediction flips
  before publication and the child reports AdmissionInterrupted. If broken
  comes first it excludes loss. No observation before exit leaves None.
  Successful directory sync clears pending and leaves the old wrong
  prediction, whether observed before or after sync. No send can follow
  stop. Loss after sync, at pre-queue, queued or flushed first ack also
  misclassifies owner/expiry while Prepare still waits. First socket loss
  and first queue failure already classify interruption correctly.
* Confirmed and Acknowledged pending both produce Indeterminate on broken
  and agree with owner loss or expiry in either order. A successful
  Acknowledged write can set parent Committed despite stop in this graph.
  Compare that separately with the actual stopping sample. Reload and
  Catalog have a notice, no instance barrier. Second ack loss or queue
  failure yields Indeterminate. Queue failure requires a durable predecessor
  at the send cut, hence no pending write there.
* After stop, fresh Prepare and Admitted cannot succeed. Reserved can
  still be buffered with child Reserved, durable Prepared, owner and live.
  This includes exact stop before frame and even a repeated Reserved after
  a failed Confirmed write under the current guards. It can only generate
  Confirmed, hence the same failure. Owner loss/expiry disable that fresh
  acceptance. A queued or flushed socket loss already has a durable ack
  predecessor and cannot create a conflicting Prepared write. Keep these
  edges, including abstract retries that a closed native channel cannot do.
* Stop alone, refusal, stale receipt and exit do not synthesize a tag.
  After issue, finish can win even after stop while Active. First exact
  winner sticks through later finishes, loss, observation, live Requested
  and reaped stop. No pending Prepare remains. Reconcile may change parent
  status and retirement clears records, neither changes child evidence.

This covers value changes, including equal-value rewrites. A generic
loss outside a known outstanding callback does not prove a native failure
string. In particular a child may have completed before the parent detects
loss. Do not infer a callback from Intent alone, the absence of Reserve,
or the terminal winner.

## Native ordering and limits of correspondence

`odin/cmd/noko/desktop_instance_darwin.odin` wires prepare and reserved to
`odin/desktopjobs/child_darwin.odin`. child_barrier sends on a separate
process, checks parent identity, owner lock and deadline while waiting,
then checks exact reply and admission again. It can return false while the
service is still in the writer. In `odin/instancehost/run_darwin.odin`
visit_reserve:263–270 maps failed Prepare or its surrounding authorization
check to AdmissionInterrupted and returns no change under the key lock.
Only after successful transaction does the caller set owned. Lines 382–401
map false reserved to Indeterminate with the reservation retained. A
successful reserved callback followed by failed authorization takes the
distinct abandonment path. Receipt alone does not prove callback return.
The child unwinds and releases the writer independently of parent reap.
The test child's result file observes the returned value. Production
sends at most the applicable notice, not a mutable failure string.

In `odin/desktopjobs/slot_darwin.odin`, slot_turn samples stopping,
slot_messages checks frame identity and deadline, rejects stopping Prepare,
and calls slot_write synchronously. Reserved can drain under stop. Expiry
before frame validation cannot realize this prefix. After validation,
owner_bound precedes the workerhost write. In
`odin/workerhost/desktop_job_darwin.odin:265–316` the exact predecessor,
temporary write, file sync, close, predecessor recheck, rename and directory
sync belong to one service call. The child can lose liveness at any of
these cuts. There is no second concurrent parent turn. Model loss here
represents an external condition and stop obligation. Requested at that
cut is not necessarily already published to snapshot. Distinguish actual
request_stop, show and the externally observed snapshot in replay.

Success advances saved only after directory sync. The pre-send hook then
precedes fresh stop, deadline, authority, owner and queue checks. A live
queue is distinct from flush, receipt and callback success. On failure
slot_write latches failed without advancing saved. request_stop closes
the channel and requests stop unless already Indeterminate. No ack.
Before rename the predecessor can remain visible, after rename the new
bytes may be visible without proven durability. slot_wait drains buffered
messages on exit, reaps and blocks a failed slot as Indeterminate. Uncertain
wait blocks without further signals. slot_recover refuses failed slots.
Do not equate the model's pre-rename blocked=false or later abstract
Intent retirement with permission to reuse that failed live service slot.
Fresh recovery needs its own pinned, reread, synced and locked evidence.
Prepared alone remains insufficient. This discrepancy requires a separate
native check. It supplies no evidence of an overwritten child result.

## Correction for review

1. Preserve the byte-exact historical module and the two failed verify
   results before changing any active source. In the future active
   `tests/deskproof/handoff.qnt` keep every action, guard, input, start,
   bound, directed assertion, mutant and all of safe. Change only physical
   failure assignment semantics and add separately named obligations and
   runs and deterministic history as specified below. For every nonphysical
   input word preserve the complete original sequence of typed values
   `(s, last, dispatched)`, including all outcomes and repeated rows.
   Only the frozen artifacts have a byte preservation requirement.
   Additional history changes the active ITF encoding at every start.
2. Latch the first non-None failure for the ticket. On **each** producer
   preserve an existing tag, including before observation. Leave result
   solely to observeChildFailure. Do not copy result back to repair a
   mismatch. On broken always perform the original pending clear, stop,
   blocked computation, parent status and event even after settlement.
   Preserve visibility, sync, saved predecessor, loss and all other fields
   as before. Never skip, defer or suppress the write to obtain equality.
3. Classify the first cause by outstanding exchange. For owner/expiry
   during accepted Prepare through waiting for Prepared_Ack use
   AdmissionInterrupted. The old-state predicate is instanceMode, child
   Intent and (pending Prepared or durable Prepared) in the enabled loss
   prestate. It covers both sync cuts, beforeQueue and both ack states.
   Keep first socket loss, first queue failure and broken Prepared at
   AdmissionInterrupted, second barrier failures at Indeterminate. Retain
   the old generic Indeterminate loss indication elsewhere as an abstract
   observation. Keep its original observation transition. Require separate
   evidence of actual callback entry and return for native comparison,
   including loss before frame, after receipt, during publication, after
   start or winner, and notice-only paths. Never manufacture an observed
   native result there. Leave unmatched rows open. A latch alone would
   freeze the wrong Indeterminate at state 10.
4. Prove trace correspondence by induction on identical input words.
   Project away only the added history first. Start equal. For physical
   words erase only childFailure, childResult and the result of a
   retained childFailure event for the structural comparison. Preserve
   their None/non-None patterns. No guard reads their nonempty values.
   Thus enabled choices coincide both ways, including observation and
   stutter. Other updates coincide field by field. Compare erased values
   separately against the first-cause table and actual callback evidence.
   On both histories 9 predicts interruption, 10 publishes it, 11 keeps
   both while returning Requested. Record this precise divergence from
   history. Do not globally mask any field in replay.
5. Add independent edge checks for nonempty tag stability and published
   pair stability, with the pre-edge snapshot below on every step
   including stutter. Check callback class
   from accepted frame and receipt history independently of the assignment
   helper. Require all original safe checks as well. Keep failed-write
   latching, actual key release, parent publication timing and post-reap
   no-reuse as separate native obligations. Do not force the historical
   keyHeld or blocked projections into native observations. If additional
   physical state is needed, review a separate refinement with projection
   to the unchanged action history before implementation. No exact
   arithmetic change or new Lean theorem is needed for this correction.

### History and proof obligations

Keep one `module handoff` in `tests/deskproof/handoff.qnt` and the same
stage 4 discovery entry, conventional starts, step and safe
(`deskproof.md:376–386`). Add just one model variable `history` alongside
`s, last, dispatched` (handoff.qnt:3–28). Leave Slot and Event intact.
Use four finite string fields, all initially `None` in both init and
physicalStart (40–47). Keep that constant record on nonphysical paths.
On physical paths assign it once per primitive action, including direct
calls in runs, bypasses, mutants and stutter (463–506, 554–700).
Use the current action's local event and dispatch decision, never the
previous last as a fresh input. Require these separate state invariants.

* `tagStable` requires a non-None `history.prevFailure` to equal
  s.childFailure. `pairStable` requires a non-None `history.prevResult`
  to imply that both current fields equal their respective snapshots.
  Copy prevFailure and prevResult from the **old** childFailure and
  childResult on every edge, even when dispatched is false. Neither
  retirement nor a stale ticket operand resets this evidence.
* `callbackClass` requires s.childFailure to equal `history.expected`
  and any non-None childResult to equal expected. Both snapshots and
  expected range over None, AdmissionInterrupted and Indeterminate.
  Track `history.exchange` in None, Prepare, Reserved. Set it on an
  accepted Prepare → Prepared or Reserved → Confirmed frame (188–204).
  Clear it on matching successful PreparedFlushed or StartFlushed
  receipt respectively (286–295). Refusals, notices, queue, flush and
  every other event retain it. On the first dispatched loss, queueFailed
  or persist broken (206–224, 267–273, 375–389), set expected from the
  **prior exchange** alone, AdmissionInterrupted for Prepare and
  Indeterminate otherwise. Retain it forever thereafter. None as an
  exchange here denotes the generic abstract case. This fold uses no
  producer classifier, pending/durable predicate or child output.
  Observation (392–397) never changes expected.

Prove by induction that exchange tracks the latest accepted barrier
without matching receipt and expected tracks the first producer in that
prefix. Check the frame and receipt cases above, then identity on every
other action for exchange, including buffered retries and terminal
stutter. Check the snapshots against the predecessor at each assignment.
No guard, choice, original output or safe reads history. Each corrected
base edge therefore has exactly one extension from each lifted prefix,
and erasure maps every extended edge back to it. Together with item 4
this proves both directions of reachability on words, including the
original witnesses. Distinct prefixes reaching one base state can have
different histories. Do not assume equal raw state counts.

For each start report frozen and active exhaustive counts with verdicts
and completion status. Count distinct typed triples after dropping history
from a complete reachable inventory where available, separately from full
states. For init the constant extension gives a bijection, so reconcile
against the historical 64,015 on identical counting conventions. For
physical comparisons additionally use item 4's structural projection
on both sides and report the changed predictions and observations
separately. For each trace inventory record file bytes, rows, distinct
full and projected states and compare ordered projected rows on matched
words. Exclude ITF metadata from state identity. Label prefix counts
and unavailable exhaustive totals explicitly. A stopped search or sampled
inventory cannot establish graph size or replace the induction.

### Typed trace boundary

The decoder in `tests/deskproof/replay/handoff/itf_darwin.odin:66–67,187–230`
expects 38 Slot members and only last and s. That is the legacy fixture
format, already distinct from the frozen model. Bind each trace set to
its source and schema before decoding. Keep legacy tests on their exact
two-variable path. For frozen model rows require exactly s (all 54 fields
at handoff.qnt:7–16), last and boolean dispatched. For current rows also
require history with exactly the four typed fields above. Check exact
vars membership without duplicates, corresponding row keys plus indexed
`#meta`, all event operands, bindings, enum domains and canonical integer
bounds. Reject mixed, missing, extra or mistyped fields without fallback.
Keep historical violation metadata and verdict handling isolated from
positive trace admission.

For offerTakeExact and offerInvalidateExact retain both serial (last.key)
and key (last.input.stamp) in the stimulus (handoff.qnt:84–91,108–115).
The current `replay_darwin.odin:36–38` drops input outside review.
Keep legacy operand checks separate from physical ones, including
ticket 7 and the two distinct legal physical serial starts.

Validate initial history and recompute each subsequent record from the
prior decoded state and the independent event fold. Fail at the first
discrepancy. Check false dispatch only for legal stutter with unchanged
s and last, and execute every true dispatch even on identical rows
(handoff.qnt:670–672). Compare history as model evidence only. Never
feed it to the fixture or populate native observations from it. Preserve
all original comparisons and separately check the physical observables.
Add malformed history, wrong predecessor, repeated dispatch and stutter
controls alongside the retained legacy tests.

## Regression and execution scope

* Keep the original graph addressable by the revision, path and digest
  above. For historical reproduction materialize those exact bytes under
  coordinator-owned private scratch as `handoff.qnt`, without rewriting
  the module. Require both original physical violations at the stated
  edge and preserve the init verdict. Keep historical verify failures
  recorded as failures. Separately refute safe on that frozen step under
  both physical starts. Inspect the actual failing conjunct. Replay both
  complete event words against the frozen relation, checking every field
  and the safe ten-edge preimage, then against the corrected relation
  with new expected rows. Require the same schedules to remain executable.
  For each start the exact word is publishSuccessor(1), takeExact(N,1),
  allocateTicket, review(B,"Concurrent"), launch(1,"Concurrent"), spawn,
  enterKey, frame("Prepare",1), loss("expiry"), observeChildFailure,
  write("broken"), with N = 1 for physicalInit and SERIAL_MAX for
  physicalSerialInit. Require no peer action and no added sync edge.
  Use a separate directed driver if an engine chooses a different witness.
  Never substitute a sampled violation for the original exhaustive logs.
* For later reviewed fixtures use only
  `tests/deskproof/regressions/handoff/{physicalInit,physicalSerialInit}/`
  with `prefix.itf.json.baseline`, `preimage.itf.json.baseline`,
  `prefix.log.baseline`, `preimage.log.baseline` and `receipt.baseline`
  per start. Retain both original logs and full states separately. Obtain
  typed rows by validated reproduction, compare to all 12 supplied states,
  minimize preserving start, event identity and first bad field, record
  digests, commands, seeds, tools, exits and original paths. Keep the
  existing spawn.turn baseline intact. No historical negative in positive
  discovery. No hand-edited expected ITF as evidence.
* Add directed runs for both exact words, owner substitution, failure
  before observation, and success after observation. Cover all three
  broken cuts, both instance modes, stopped buffered Reserved, failed
  Confirmed and notice-only persistence in the additional matrix. As an
  independent negative, inject a **different** failure tag only on broken
  after observation, retaining result. Refute unchanged safe under both
  physical starts. Merely reverting the latch may now write the same
  value. Also mutate both fields together to require the independent
  stability check to fail, and restore generic expiry prediction alone
  to require the callback check to fail even when equality holds.
* After formal acceptance, restrict private desktopjobs changes to
  `tests/deskproof/private/desktopjobs/{handoff_darwin_test.odin,child/main_darwin.odin,handoff_steps_darwin.odin}`.
  The first two are existing private test and child files. The third is
  a new staged companion only after separate seam approval and the
  predecessor freezes in `deskproof-repair.md:80–98,130–144`.
  Extend existing cases without changing marker counts. Drive the same
  enqueued Jobs and gated child with no competing service. Hold the
  writer at Before_File_Sync, observe real deadline expiry or owner loss
  and complete child report before releasing the fault. Require a real
  failing write at the specified boundary. The existing After_File_Sync
  predecessor move covers a **later** cut only. Use an independent
  directory descriptor and restore any isolated fixture fault. An
  observer hook alone proves no syscall failure. If the exact pre-sync
  fault cannot be injected, keep that correspondence open. Compare
  unchanged store bytes, no issue, no ack, child
  `false/Starting/0/AdmissionInterrupted` before and after the write,
  saved Intent, failed and closed channel, then blocked reaped
  Indeterminate. Contrast successful persistence without ack and
  `true/Starting/1/Indeterminate` on failed Reserved. Gate on events,
  close, join and reap before releasing owned data.
* Limit later typed replay changes to
  `tests/deskproof/replay/handoff/{types_darwin.odin,itf_darwin.odin,fixture_darwin.odin,admission_darwin.odin,compare_darwin.odin,replay_darwin.odin,replay_darwin_test.odin}`.
  In `fixture_darwin.odin:25–47,160–206` extend Fixture, open_fixture
  and close_fixture. Preserve the synchronous default for existing callers.
  Own physical observations, hook storage and companion handle in Fixture.
  Before publication seed Jobs.offer_serial and the independent hub counter
  from validated start inputs, (0,0) for physicalInit and (SERIAL_MAX−1,0)
  for physicalSerialInit. Bind the directed physical_independent_ticket_run
  to (0,6) by reviewed run identity since init records only serial
  (handoff.qnt:41–47,94–96,673–681). Reject ambiguous provenance.
  Never seed from expected s or force a successor or ticket mid-run
  (`odin/desktopjobs/offer_darwin.odin:38–42`). Attach the approved
  companion to the same table with valid pinned resources in physical
  mode. On partial setup, mismatch and success release gates, stop and
  join workers, reap children and detach hooks before releasing their
  storage, locks, owner, private home and arena. Check cleanup errors.
  Wire this through `replay_darwin.odin:50–73` and the current spawn
  boundary at `admission_darwin.odin:193–197`.
  Require strict typed input dispatch through the private fixture, compare
  init and every observable including repeated dispatch, and report the
  first mismatch. Never drive effects with expected values or replay the
  old false prediction as a positive native oracle. No production, script,
  manifest, dependency, gate or unrelated model edits. This turn changes
  only this document.

## Coordinator gates still open

Follow [the individual command sequence](deskproof.md) through
`python3 -B scripts/migration/formal.py` after readiness. Require check,
Rust simulation for each of init, physicalInit and physicalSerialInit
(1,000 samples and 1,000 traces each, depth 60, seed 12345), directed Rust
tests at seed 12345 (all 35 original plus 10 physical and every addition),
exact nonempty inventories, then definedness and exhaustive Veil safe
for each start with unchanged step. Verify all additional obligations
separately. Refute noPreparedLoss, noStartLoss, noBlocked and safe with
skipPrepared, skipConfirmed, replaceRoute and replaceLevel from original
init. Require each intended fault. Run new negatives separately, Rust
first 20,000 × 60 seed 42 then automatic Veil as needed. Preserve the
under-10,000 state target as an outstanding design issue given 64,015.
Never truncate or shrink bounds to meet it. Any split must retain the
whole gate and prove shared histories.

For the added checks use the following individual coordinator commands
(`scripts/migration/formal.py:641–675`). Substitute MODEL =
`tests/deskproof/handoff.qnt`. Run verify separately for each START in
`init`, `physicalInit`, `physicalSerialInit` and each PROPERTY in
`tagStable`, `pairStable`, `callbackClass`. Run refute for **each** physical
START with (PROPERTY, MUTANT) equal to (safe, changeTagAfterObservation),
(tagStable, changePairAfterObservation), (pairStable, changePairAfterObservation)
and (callbackClass, genericExpiry). Require the specified bad edge and
unchanged safe to hold on the pair and expiry counterexample prefixes
through that edge. Keep the frozen safe refutations separate, using the
frozen MODEL and original step for both physical starts.

```sh
python3 -B scripts/migration/formal.py raven quint verify MODEL --init START --step step --invariant PROPERTY
python3 -B scripts/migration/formal.py raven quint refute MODEL PROPERTY --init START --step MUTANT --sim-samples 20000 --sim-steps 60 --seed 42
```

Keep three slots, serial 2^56−1, display 2^53, max u64, duration
1..86399000 ms plus 2000, TERM/KILL 1000/1900 and every existing boundary
and witness. Record old and new verdicts side by side, complete log paths,
final exits, state and row counts, keys over source/imports, options,
versions and Raven pin. Reuse only intact matching passes. Limit searches
to 180 seconds and two heavy jobs globally, long last. Timeout is no
verdict, no identical retry. One isolated kill retry. Missing engine leaves
the gate open. Java only for a named native no-verdict with recorded
reason and immediate teardown.

Separately run current replay for every directed and seeded trace and
the two regressions with trace, fixture, consumer, dependency and build
identities. Require private desktopjobs 31 markers, retained harness and
other owner inventories, scoped Odin check/vet, changed and importer
tests with fatal bad memory, applicable sanitizers, safety, package and
check-mode gates at -o:none. Keep all remaining project models, proofs,
mutations, discovery, acceptance and the single full mise run test for
final integration. No verification was executed for this design.
