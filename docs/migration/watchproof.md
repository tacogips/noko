# Attempt watch proof and replay contract

Scope is survey ranks 1 and 2 at 59138034. The unit of authority is the
**selected journal prefix**. For every cut, replay must reconstruct the same
keys, cursor, charges and usage as live selection. No reconstruction grants a
send or launch. This is a design based on source inspection. Both phases are open.

## Evidence to keep

* `tests/progress_cuts/model.qnt:158–221` covers one monitored attempt,
  including unknown append, orphan, receipt, reserved and dispatched reopen.
  Keep `gate.py:20–75,116–190` intact (17 directed runs, refused run, six
  compiling controls, Rust 80 × 24 seed 12345, replay and process cuts).
  `tests/attempt_watch/budget.qnt:safe` bounds total at four and restarts at
  one. Its replay calls `watch_debit` with two initial issues then one unit
  per operation. Keep all three directed and 80 × 24 **TypeScript** traces
  at seed 12345. Branch labels do not bind a debit to a selected key.
  Add exhaustive verification of that same safe predicate once.
* `odin/runprogress/attempt_watch_budget_test.odin:7–65` checks refusals
  preserve counts and rejects stale ingress. In `odin/recovery`,
  `attempt_watch_codec_test.odin:60–end` rejects a changed scheduler mode and
  `attempt_watch_delivery_test.odin:9–end` asserts Answered then Unknown
  commits Latched/Uncertain/Stop_Attempt and a duplicate grants nothing.
  `odin/runhost/attempt_watch_interruption_darwin_test.odin:13–74` distinguishes
  absent, zero and unknown costs and requires definite delivery receipts.
  `odin/flowrun/interruption_darwin_test.odin:88–96` rejects pre-join, wrong
  epoch, token, sibling and route. Keep these as component assertions.
* `tests/attempt_watch/native.py:333–534` checks actual steer counts, fresh
  successors, held-sibling refill, empty window used=2, item replacement,
  progress racing a wrong reply, expiry over depletion, corrupt and duplicate
  frozen suffixes, replacement cuts, grant substitution and selected delta
  tampering. Preserve these, the Miko lane and all original timeouts.
  `odin/runstate/watch_refill_test.odin` proves by example that four items
  at width two and limit six refill index 2, while limit four waits then
  stops at used=3 with no uncertainty, and rebuild equals live state.
  Missing are intermediate selected generations across these races and
  partial-group and join funding after extra charges.
* Reuse `odin/runprogress/proofs/AttemptWatch.lean` (exactDebit,
  selectedWithinBounds, twoClaimsCannotShareLastUnit, bothModesSpendSameCap)
  and `odin/flowrun/proofs/{Flowrun,Window,DynamicWave}.lean`
  (batch_open_funds_every_item, reserve_funds, join_credit, join_once,
  room, join_no_reissue). Dynamic issue needs remaining items plus join.
  `runstate/admission.odin:69–80` requires commands for dynamic items and
  forbids monitored commands. A dynamic watch is unreachable. Exercise the
  actual .Normal sliding static and .Window paths. Leave legacy batches,
  command fanout and existing window proofs and replay untouched.

## Phase 1 — proof artifacts only

Add the following under `tests/watchproof/`. Keep separate finite graphs for
delivery and refill. Share the selection rule and use identical concrete
prefixes at their intersection. Each starts at init with op="init". Record
every action and external input in the post-state. Use an independent history
of selected row kinds, keyed rights and settlements as the oracle for safe.
Represent digests by equality classes (previous, candidate, unrelated),
tickets by indexed slots with immutable serials, and attempts by old/current
generations. Never alias the old key to the new occupant. Use a finite choice
of scenario at entry, deterministic setup via real actions, then enable both
orders of competing events, stutters and late duplicates. Keep only relevant
watermarks and last input, summarize closed rows by totals. Target under
10,000 reachable states per graph, measure and report. Split by independent
prefix if necessary. Exhaust to closure without a depth guard.

### delivery.qnt

Use source then two agent tickets A and B, width two. Track selected versus
provisional head, receipt and owner, reservation and dispatch revision, spent
right, job token, start, binding, producer and engine sequences, attempt
phase, ordinal, mailbox, pending receipt, fence, join, effects, costs and
budget. Allow sibling selection while A owes a reply. Test both winners.
Use milliseconds, check 1000, stall 2000, grace 2000, run duration 20000,
step timeout 8000 and the unclipped case. Partition samples at one before,
equal and one after each due point, including coincidence, regression and
clock loss. Retain exact timestamps in replay. Cancellation precedes timeout.
Check last heartbeat separately from last progress, next tick and delay,
claim and delivery times, due=min(saturating claim+grace, expiry), remaining
run and step time. No tick while pending. Delivered grace starts at delivery.

Use one directed `NAME_run` per row plus named variants for every alternative.
Refute `neverNAME` separately for each canonical postcondition below. Test
the actual fields together, never a scenario tag. Require safe throughout.

* Epoch — old generation refused after reuse with sequence unchanged.
* Answer — one take, Answered, committed Superseded and no pending ordinal.
* Uncertain — Answered then Unknown with a latched fence.
* Select — second reopen after lost acknowledgement with one selected
  nudge, zero takes and Ambiguous.
* Replace — rotated replacement with same serial, higher attempt and R=1.
* Freeze — cancelled terminal head unchanged after one definite suffix.

| NAME | Input order and required outcome |
|---|---|
| Epoch | Rotate Reserved on takeover, dispatch with a fresh grant, reuse slot. Old stamp gives Inactive, isolated old key Stale_Key, old generation Stale_Generation, duplicate/gap Bad_Sequence. No advance on refusal. A forward gap at collection loses evidence. Current contiguous output gives Progress. Heartbeat gives Liveness at ingress and leaves stall due unchanged. |
| Answer | Select Tick/Send_Nudge, publish, take twice (true then false), output before result watermark, select Progress then Delivered or Failed. Answered still owes one receipt. Result commits Superseded, clears pending without refund. Wrong binding/ordinal and duplicate callbacks have no authority. |
| Uncertain | Same race with Unknown, including timeout after take. Latched/Uncertain fences, no repeat or replacement. Timeout before take gives Failed. Without intervening progress definite failure escalates to rerun, delivered silence at grace to handover on a live capable session. |
| Select | Stage nudge, cut before selection or lose acknowledgement after selection. Resolve predecessor versus successor on two reads. Only successor includes charge. Unknown_Commit invalidates cursor and returns Unknown. Neither grants delivery. Recover with outstanding Dispatch freezes Ambiguous absent higher priority stop. |
| Replace | Select stall stop, fence and request job stop. Missing exit/join/retirement or unsafe effects at Stop_Confirmed gives Denied/Teardown and no successor. Matched definitive joined interruption gives Applied. With eligible next mode, fresh authority, usage and room, select Replace_Reserve once. Rotate unclaimed successor on recovery without debit. Crash after successor Dispatch freezes Ambiguous. |
| Freeze | Cancel before selection or after debit before send. No send, retain only selected charges. Global expiry freezes Timeout. Step expiry during replacement selection withdraws replacement, preserves stop plus usage via Watch_Meta, then Timeout. Frozen definite accounting can add one suffix for an outstanding key without changing terminal head. |

Require debit before exposure, one take per selected ordinal and one launch
per consumed dispatch right. A visitor, orphan, failed receipt publication,
lost owner or stale grant cannot authorize effects. Require the spent right,
matching started ring, intact evidence, definitive transport receipts, matching
retired job, route, owner, grant and epoch for interruption projection. Active
stall needs job-scoped stop and fence. Frozen projection is accounting only.
Exercise each missing fact separately. Preserve ordinary job mapping.

### refill.qnt and Refill.lean

Use `I = scheduler.used`, selected nudges N, replacements R, sealed limit L.
Prove the missing sliding-group and shared-room composition over naturals
before replay. For every valid prefix, `I + N + R ≤ L ≤ 256`, `R ≤ cap ≤ 32`.
Scheduler room is `L-I`. Spendable room is `L-I-N-R`. For capacity c in
{1,2}, static n in 1..8 and next i<n, at a group boundary i%c=0 require
`b=min(c,n-i)` scheduler units. After k<b issues in that group scheduler
room is exactly opening room minus k, at least b-k. Extra selected debits
reduce spendable room independently. Inside the group do not reopen funding.
Insufficient group room waits (.Idle) while live, then .Prepared with
.Step_Limit and zero issues. Full capacity is Idle. Window n in 0..254
needs n+2 before source and n+1 after source. Join requires all items done.

For either mode prove by induction on selected rows that each positive issue
delta d equals Reserve.issued_count, including pure source and join, and
reduces spendable room by d. Nudge and either replacement reduce it by one.
Recovery rotation, Dispatch, settlement and rejected proposals cost zero.
Count join once using its unique serial. For valid requests show Restart_Cap
precedes Root_Limit and refusal leaves counters unchanged. Bound widened
three-u32 sums, guarded subtraction, increments and n+2 before narrowing.
Prove disjoint active/retired keyed usage union preserves exact sum under
transfer and permutation, with checked u64 addition iff the sum fits.
Bound count fields by selected launches/records (runstate MAX_REVISION
4096). Overflow must never wrap into a valid total. No new ABI or axioms.

Use the same run/refute convention. Canonical targets are Partial (item 2
live beside A at L=4), Last (selected nudge, refused item, I=3,N=1),
Join (window Step_Limit with two done and no join after the extra debit)
and Pair (second reopen with two reported, one zero, positive units and
no pending after B then A).

| NAME | Required selection and comparison |
|---|---|
| Partial | Static n=3,c=2, complete B first. L=4 admits last item while A lives but cannot fund join. L=5 funds join once. L=3 waits then stops. Include width one and full-group short/exact/surplus. |
| Last | At I=3,L=4 race nudge against final static issue in both orders. First wins. Refused debit gives Root_Limit and host Stop(Watch_Budget) → Step_Limit. No provisional serial survives. Also race rerun and handover for cap=1 with root room, in both orders. Second gets Restart_Cap, definite exhausted stall ends Timeout. |
| Join | Window n=2,L=3 refuses before source. L=4 funds source, both workers and join. Spend one on a nudge before join and scheduler credit remains but shared debit fails. L=5 permits both. Cover empty window, capacity one, cancellation at refill and duplicate join. |
| Pair | Finish B before A, settle reported zero and positive cost, then reverse. Replace A with absent definite cost on old key and pending successor. Old completion is Stale on a live changed key. Fresh-id equal Usage is Idle, conflict is Conflict/Usage_Conflict. Duplicate physical suffix is corrupt. Reopen twice with identical totals and ordered outputs. |

Check all selected prefixes against the row sum. Pair Complete or Stop_Confirmed
and eligible Usage in one delta, same old key, route, sample, session and
teardown, consecutive engine IDs. Replace_Reserve requires accounting.
Launch count equals pending + reported + unreported, zero is a subset of
reported. Unknown stays pending. Include exact u64 maximum and one over
via separate addends in native vectors, Invalid/Usage_Overflow within an
engine, failed retired add or overflow flag across lines. Include maxima
8/254, 256, cap and nudge 32, attempts 33, invalid counts and saturated time
in native boundary vectors. Representative model values never replace limits.

### Native trace alignment

* A selected Start leaves the watch session Absent. The Codex binding notice
  selects a keyed Heartbeat in Watch_Meta at the current dispatch epoch.
  This advances the engine request ID and heartbeat time and leaves the
  output watermark and progress time unchanged. Delivery records this
  notice as `Heartbeat` with `outcome = "session_open"`. The Epoch
  ingress liveness probe remains a separate `watch_admit` call.
  `Answer_run` and `Join_run` each select the notice before the Tick at
  2006. `Clock_absent_session_run` exercises the same stall with the
  session still Absent and requires a rerun stop with zero nudge debit.
  Compare the underlying selected metadata and the proposed engine effect.
* A duplicate join claim at the scheduler seam is another Reserve request.
  `Partial_join_once_run` requires Idle, the same selected head and one
  charge. The pure join remains an active Reserved key even with an empty
  worker cursor. `Pair_run` and `Pair_reserved_join_recovery_run` require
  a selected Recover row on each reopen, stable ticket serial and ordered
  outputs, fresh attempt, new reservation revision, zero dispatch epoch
  and no scheduler or watch debit. In native replay the Recover record has
  the rotated key in `issued[0]`. Its issued count describes the recovery
  wave. The model's `issuedCount` records the scheduler debit and is zero
  on that row. Model journal revisions and positive dispatch epochs count
  from the header at zero. Native journal revisions count from one, and
  modeled attempt numbers represent per-ticket generations. Engine IDs
  are per-line request IDs, with initialization at one and the initial
  Claim and Start at two and three.
* Delivery Tick first arbitrates against the scheduler. Cancellation
  selects Stop(Cancel). Clock loss selects Stop(Clock_Lost) with time pinned
  at the previous selected sample. When both hold, Cancel wins and the
  time remains pinned. A regressed reading or run expiry with a valid clock
  selects Poll/Timeout at the supplied sample. A step expiry blocks the
  engine Tick. The equal and after cases require a separate joined definite
  Timeout completion and its absence-of-cost receipt. A scheduler terminal
  row maps to the host's `Committed`, including when the engine did not run.
  Before the check, at a step expiry, or with an outstanding delivery, the
  no-row Tick leaves the host wake schedule alone. An engine Idle Tick can
  report a shorter delay hint while the host schedules another full check.
* Select separates the candidate from the selected head. A staged Tick and
  digest read select zero rows. Lost acknowledgement returns host
  `Unknown` with store reason `Unknown_Commit` and invalidates the cursor.
  On the successor branch the nudge debit is durable and the caller has no
  send authority. On the predecessor branch the debit remains absent.
  Inspect the selected prefix on both reads and rebuild with a fresh cursor.
  An open dispatch makes the first mandatory Recover select Ambiguous and
  the next reopen observes the frozen head. The before-selection cancellation
  branch selects the cancellation row against the predecessor.
* Usage paired with a selected Complete or Stop_Confirmed carries the same
  unbound session scalar as the joined decision. A refused retired addition
  leaves both the selected totals and the overflow flag unchanged. A selected
  active plus retired aggregate can still report overflow. A frozen suffix
  settles a retained outstanding line, so its cost remains in the active-line
  aggregate through readback and both reopens. Its engine Usage ID is the
  next ID on that line. Test a duplicate physical suffix as a corrupt read.

The existing public Delivery runner needs separate dispatch for the session
notice and the ingress probe, scheduler priority before engine Tick, and the
private delivery, evidence-ring and selection operations. The Refill runner
needs to dispatch Heartbeat and distinguish the Watch_Meta engine operation
in its row comparison. It also needs to refresh the active key map after
Recover and decode the rotated key from the record's issued array. The
retired-line fresh-ID Usage cases exercise the recovery engine's historical
decision. The host has retired that line by the time Pair reopens.

## Phase 2 — after proof acceptance

* Add `tests/watchproof/replay/main.odin`. Decode inputs only. Compile the
  literal/agent/pass plan shape from `tests/attempt_watch/native.py:47–64`.
  Drive runstate.create/prepare or window_prepare with distinct workspaces
  and caches, runprogress.watch_admit/watch_debit/replacement_allowed and
  recovery.init/encode_watch_input/decode_watch_input/replay_watch_input/inspect.
  Compare init and every step including refusals, all fields above, statuses,
  reasons, effect permissions, receipt counts, selected revision and chain,
  cursor next/done/live/dropped/joined, ticket order and terminal dispositions.
  Derive identities from actual reservations. Never install expected outputs.
* Private mailbox, selection and aggregate state require a small
  `odin/runhost/watchproof_darwin_test.odin` test consuming the same witness
  inputs. Use a private store and real Session, watch_prepare_delta,
  watch_advance/watch_append, watch_send, watch_command, watch_delivery, watch_result,
  watch_delivery_resolved, watch_pair_usage, watch_fold_record,
  watch_fold_totals and watch_suffix_read. Compare live selection with fresh
  runstore.replay_watch and rebuild_watch/recover_watch using the production
  visitor and window validator. Match the entire stamp and selected blobs,
  reject sibling swaps and stale cursors. Use actual pre/post selection cuts
  for the two possible durable prefixes. Keep the actual Unknown_Commit
  assertions in runstore/cuts_test.odin:76,436 and window_store_test.odin:185,199.
  The private select_fn is unavailable through append_watch. Compare durable
  outcomes across process death separately from those return-code checks.
  Retain physical pool/peer tests for watch_settle and watch_project_interruption.
  Exercise watch_delta_synced and watch_before_send with the existing driver,
  count sends, starts, exits and joins independently and reopen twice in
  separate processes. No exported test hooks or second host implementation.
* In isolated source copies require one anchored edit, successful compile
  and first mismatch at the named action for each control. Drop generation
  check (Epoch admission), reset progress on heartbeat (Epoch timer), allow
  second take (Answer command), ignore joined (Replace confirmation), skip
  replacement charge (Replace selected R), omit N from room (Join claim),
  add retired usage twice (Pair closure), accept an uncharged replacement
  (Replace fold of a charge-stripped delta). Record step and field. Build errors,
  crashes and unrelated failures do not kill a mutant.
* Keep owners stable through callbacks and join, lock mailbox fields together,
  copy retained borrowed inputs, check allocation and rollback, wipe sensitive
  buffers and release once. Use private offline fixtures, bounded barriers,
  reap children, close descriptors and check cleanup on all paths. Resolve
  the AGENTS build root before isolating HOME and temp variables. Keep traces
  and binaries under .raven, retain failing seed and ITF, minimize and replay
  before checking a reproduced regression into tests.

## Coordinator acceptance

Use one reviewed compatible group when available. The current
`scripts/migration/formal_gates.py` has no watch group. Reserve `group test`
for final integration. Discovery or simulation alone cannot satisfy search.
Keep the existing group, bootstrap, negative fixtures and freshness gates.
For uncovered parts only, prefix the following command forms with
`python3 -B scripts/migration/formal.py`. M denotes each new model path,
P its neverNAME, D a fresh trace directory per invocation.

```
raven quint check M
quint test M --backend rust --match '_run$' --seed 12345 --out-itf D/{test}.itf.json
quint run M --backend rust --invariant safe --max-samples 80 --n-traces 80 --max-steps 24 --seed 12345 --out-itf D/{seq}.itf.json
raven quint verify M --invariant safe
raven quint refute M P
raven quint verify tests/attempt_watch/budget.qnt --invariant safe
raven lean prove tests/watchproof/Refill.lean
```

Run the budget and Lean lines once overall. Require complete directed and
seeded corpora before replay. Check
`raven veil install --check` readiness. Automatic verify includes definedness
and exhaustive Veil. Refute uses Rust 20000 × 60 seed 42 then Veil on miss.
Require exit 0 and holds safe or violated P respectively, with witness.
Exit 1 is the opposite verdict, 2 configuration error, 3 no verdict.
Missing engine leaves gate open. Two heavy jobs globally, 180 seconds per
search, never repeat a timeout, retry a system kill once alone. Java only
for one named model after native no verdict with recorded justification and
teardown. Preserve native evidence.

Record exact command, inputs and transitive imports, options, tools, Raven
commit, engine, state count, seed, final exit and complete log path. Reuse
only matching passes with intact logs. Recheck changed dependencies and
keep current consumer replay independent. Require zero mismatches, leaks
and bad frees. Coordinator retains all gates in noko-attempt-watch.md,
package and importer tests, vet, safety, applicable sanitizers and check
modes (-o:none except release), then full test once at final integration.
No scheduling, validation or production changes belong to this contract.
