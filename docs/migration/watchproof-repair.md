# Attempt watch repair by selected prefix

## Invariant and scope

At every prefix, the same immutable selected rows must give the same stamp,
ordered dispositions, outstanding keys, engine images, charges and usage in
live selection and cold replay. No read, staged candidate, lost acknowledgement
or recovery creates a volatile permission. Only selected Reserve issues add
I, only selected nudge and replacement claims add N and R. One eligible
old-key settlement changes accounting once. A terminal head, cause, cursor
contents and closure order are immutable even when its accounting suffix grows.

This extends [watchproof](watchproof.md) in full, including the earlier gates,
and [attempt watch](noko-attempt-watch.md). It implements the design portion
of the independent adjudication in `.riela/formal-watchremedy-plan.json`.
All verdicts remain open. The following is a repair sequence for test sources
and reviewed proof artifacts only. No production, provider, dependency,
gate, compiler, driver or scheduling change is authorized here.

## Evidence and checkout findings

* Base inspected at bb8bd1d74dfe97e3338e0030179d1ba467894480. The supplied
  `.riela/incoming/wprun3.log` supersedes wprun1 for triage. Of 17 controls,
  14 report Successful including both drains. Joined authority, joined suffix
  and selection expiry all fail at the active-turn assertion (line 556 in
  that run). The roster check failed. There is no independently recorded
  wrapper exit here. This does not establish that a process launched, that
  the wait expired, or that any later assertion works.
* **Finding from the tree comparison.** The tested fixture fixes are absent
  at this base. Compare the two runhost test files against 606b2472 (nested
  home and mode guard from fd7a2c3e, count type from 606b2472). Integrate
  those exact hunks once in their respective scopes below if still absent.
  Keep intervening edits. Do not import unrelated commits. Establish the
  same roster baseline on the integrated tree before diagnosing beyond it.
* **Peer hypothesis.** The inline DELIVERY_PEER in
  `odin/runhost/watchproof_delivery_darwin_test.odin:480–500` returns an
  empty initialize result and assumes fixed request IDs. The working
  protocol fixture `tests/attempt_watch/peer.py:18–61` echoes IDs and
  returns codexHome from the child environment. The inline reasoning
  notice lacks turn scope. Neither difference is a proven cause. The wait
  also exits on job readiness. Distinguish pre-launch refusal, early exit,
  negotiation rejection, activation and timeout before attributing failure.
  The fixture clock is a plain field passed to the pool as now_checked.
  Synchronize every read and write before concurrent use.
* `watchpub1.log` contains 36 directed and 15 seeded first diagnostics,
  including Publish, ingress, settlement, selection and Tick. The two
  formal-wp-*-full.json handoffs describe earlier source checks, not full
  execution. Keep all logs and the four original ITFs in the incoming
  directory immutable. No original 49 or 65 is supplied here. Obtain
  original corpus evidence through the coordinator, or regenerate from the
  exact original model and pins and record provenance and differences.
  Never describe a regenerated trace as an archived original.

## Order and ownership

1. Freeze the original model sources, import closure, assertions, witnesses,
   diagnostics and roster by revision and digest. Review the invariant,
   semantic deltas below and field mapping independently. Record original
   and proposed predictions for identical input prefixes, including the
   first different field and every downstream difference. Old failures
   remain separate negative regression evidence. Replay original inputs
   against both contracts. Where a new terminal prevents a former tail,
   retain the complete old execution and check the tail as post-terminal
   refusals in a separate test. Keep a monotone companion reaching the
   original competing decision. Never shorten a trace to claim success.
2. Formal owners exclusively edit `tests/watchproof/delivery.qnt` and
   `tests/watchproof/refill.qnt` respectively. Keep prefix.qnt and
   Refill.lean unchanged. Use local history predicates over selected rows
   plus bounded independent facts for lost versus definite closure and
   volatile actions. Preserve every existing safe conjunct, never predicate,
   named run, expectation, parameter domain, race order, failure choice,
   stutter and bound. Add directed paths and stronger conjuncts separately.
   If an old assertion cannot coexist, retain it on the original graph
   and leave that conflict open for independent resolution. No exact
   arithmetic change is proposed. Any such change requires its Lean
   statement and proof first, without new axioms, admits or ABI changes.
3. Coordinator checks, simulates, exhausts and refutes each amended graph,
   checks the relevant proofs and records old/new verdicts. Require review
   of amended sources, traces and intact scoped evidence at the exact
   revision **before dependent Odin work**. Neither matching production
   nor making search pass justifies a correction. Stop the affected lane
   on an unexplained difference or missing verdict.
4. After clearance, one support owner alone edits `tests/watchproof/witness/`
   (input, plan and new portable comparison helpers). Freeze those interfaces
   first. Keep original exact input schemas and a distinct strict expected
   schema per reviewed version. Offer an optional admitted worker timeout
   while preserving the original plan generator. Factor reusable public
   calls and observations here without importing runhost or platform code.
   Then use these exclusive parallel scopes, all paths relative to the repo.

| Owner | Only writable files | First deliverable |
|---|---|---|
| Portable Delivery | tests/watchproof/replay/main.odin | Epoch and replacement prefix, then all public operations |
| Physical Delivery | odin/runhost/watchproof_delivery_darwin_test.odin | Restore nested home, isolate peer, prove three controls and retain take witness |
| Mixed Delivery | new odin/runhost/watchproof_delivery_replay_darwin_test.odin and watchproof_delivery_observe_darwin_test.odin in that directory | Complete Session witness and visitor |
| Refill | odin/runhost/watchproof_darwin_test.odin, watchproof_refill_limits_darwin_test.odin and watchproof_refill_replay_darwin_test.odin in that directory | Restore typed limit, priority, raw rows, ledger |
| Store | new odin/runstore/watchproof_selection_darwin_test.odin only if needed | Private return-code injection using existing cuts machinery |
| Process | tests/watchproof/cuts.py only | Add observations at existing barriers, keep original invocations |

The physical owner first makes the minimum shared fixture setup/teardown
available within the gated test package. Current file-private declarations
cannot be called across files. Keep scenario helpers private to their file.
Freeze this seam before mixed integration. No exported hooks, duplicate
host, test import into production or concurrent edits of shared files.
Coordinator alone owns execution, isolated mutations, evidence and final
integration. Review is independent and read-only with respect to these files.

## Semantic deltas requiring review

### Terminal sets and identity

A crash between publication and observation loses process-local knowledge.
Two runs with the same durable Dispatch can differ in whether a worker ran.
Recovery must protect both. Keep Delivery.outstanding as the spent/unjoined
observation in delivery.qnt:68–75. Add a separate terminal set derived by
folding Dispatch by full key, removing definitive closures and superseded
generations, retaining Lost. Check independently against all uncertain
identities and sorted closed dispositions, including Unlaunched Reserved
and definitive decisive failures. Never infer spend, Start, cost or suffix
eligibility from this set. Keep the old suffix subset invariant and require
terminal membership and positive physical evidence too. See runstate
admission.odin:114–132, transition.odin:20–56,314–328 and window_bridge.odin.

* In 9.itf.json step 24, cancel at 2006 gives Cancelled, I/N/R = 3/0/0,
  A and B uncertain, only A spent and started. Vary B through Reserved,
  dispatched unconsumed, consumed before Start, started and definitely
  complete. Check seeded 49:16 and 65:20 separately.
* In Replace_dispatch_crash_run.itf.json step 18, require Ambiguous,
  successor serial 2 generation 3 alone uncertain, empty old spent/unjoined
  set, zero successor launches and no added usage. Distinguish selected
  Claim accounting from physical starts.

### Engine, journal and attempt clocks

A reservation is revocable before Claim. Counting that future operation as
committed would make rotation spend an ID without an engine receipt.
Keep the old engineSeq projection explicitly as a forecast on replacement
reservation and rotation (next Claim ID minus two). Add an actual line
revision derived from every selected primary request and paired Usage,
including committed denials. Check continuity against engine receipts.
Keep attempt event sequence, reservation revision and dispatch epoch separate.
On the original stopping path, initialization 1, Claim 2, Start 3, stall 4,
confirmation 5 and Usage 6 leave four post-Claim requests and forecast 5
at step 15. Recover still leaves revision 6. Only Dispatch selects 7,
then authorized Start 8. Compare old engine and reset successor slot,
same ticket, increasing attempts, R=1 once and no extra issue. Exercise
immediate and rotated dispatch. The physical binding Heartbeat adds its
own ID when present. Never force it into the session-absent trace.

Map model header zero to native one and positive journal epochs accordingly.
Preserve zero for absent dispatch, even if the old slot epoch represents a
Recover reservation. Derive generation classes 1,2,3 from actual issued
keys per ticket. Compare full native identity before abstraction. Map
tokens, binding, grant freshness, route, owner and digest by observed
identity relationships. Do not equate a job token or binding numerically
to a journal revision. A fresh authority still matches the sealed grant.

### Arbitration and temporal order

A stale clock cannot certify remaining authority even when no capacity is
available. After structural, identity, revision, terminal and worker
validation, apply cancellation, then clock loss, regression below selected
high water or root expiry at equality, then recovery ambiguity, before
capacity, funding or attaching a proposal. Use Stop(Cancel), Stop(Clock_Lost)
or Poll/Timeout as appropriate. Pin loss to last selected time even under
cancel. Preserve raw regressed input and unchanged high water. Add an
independent predicate requiring the priority winner, exact row/sample,
unchanged serial/debits, no proposed attachment or effect, and correct
dropped items and closure. Check engine refusals before preparation
separately. A callback timestamp alone never advances scheduler time.
Apply to both graphs wherever a valid scheduler operation is attempted,
including fixed-time Delivery actions after later Tick or delivery events.
Keep step-only expiry separate from root stop.

Refill.issue currently tests full/short first. In Window n=3 c=2 L=5,
start A/B, Heartbeat 10, Nudge 2006, Reserve 11 must select Poll/Timeout,
last_ms 2006, I/N/R=3/1/0, two uncertain. At 2006 full capacity gives
Idle. Add paired regressed and monotone probes for Reserve 11 with room
after B completes at 2010, width one after 2010, receipt 2007 after sibling
2010, Cap stall 2006 after nudge 2009, Overflow B 10 after unknown A 11
and Line redispatch 2008 after B 2010. These are source predictions.
Preserve all funding races at valid times.

### Observation boundaries

Transport, selected engine state and volatile host state have different
lifetimes. Preserve original claim, due and Delivered receipt sample as
history. Observe active due separately (cleared on retirement), callback
sample, watermark, engine delivery_ms, actual status/reason, attempt phase,
fence and job stop. Answered can retain zero engine delivery time despite
a Delivered receipt. Unknown requires Latched/Uncertain even if the old
step reason was None. Keep the old action reason and compare the engine
reason separately. Distinguish scheduled next poll from computed delay.

Finding from delivery.qnt:386–410 and attempt_watch_drive_darwin.odin:199–226:
the graph requires all producer output collected at result, but the callback
only orders output up to its captured watermark. Later output cannot
retroactively delay that receipt. Retain the drained path and add an
interleaving selecting the receipt after its covered output and before a
later event, respecting binding notice order. Require monotone collection,
no crossed watermark and later progress exactly once.

A committed denial can be observed before host closure. Keep the original
Denied/Teardown endpoint and add a continuation and a crash there. Represent
both selected prefixes of expiry even when one original input spans both.
Use history assertions on each intermediate image, with no invented extra
engine request. A missing physical prerequisite may prevent even a proposal.
Test that refusal at its real boundary and separately test the scalar
confirmation contract. Do not claim identical host rows if they differ.

## Native increments and required observations

### 1. Restore the physical baseline

Use a private canonical scratch root with separate store, work and strict
descendant grant home, owner-only directories and executable. Reject equal,
inverted, substituted and untrusted grants before launch. Retain manifest
commitment and launch-time revalidation. Follow native.py:68–101 with a
private copy of the offline protocol fixture or a fixture-local JSON peer
using the same isolated interpreter wrapper. Echo parsed IDs, verify
app-server, actual HOME=CODEX_HOME under granted child root, negotiated
sandbox, ephemeral thread, approval policy and granted configuration.
Return the actual child codexHome, distinct thread and turn IDs, scoped
inProgress, exact interrupt scope, acknowledgement and interrupted terminal.
Keep the stalled turn silent. Test malformed negotiation separately.
Use only redacted milestone flags, no payload, path or credential logging.

Require a nonterminal Dispatch, occupied matching slot, nonnil job and
nonzero token before polling. Bound waits by independent monotonic time
and original timeouts. Record exec, initialize, initialized, thread,
turn, ring activation, selected Start, binding notice, interrupt, terminal,
EOF, exit and pool join separately. On early readiness drain and join,
report last milestone, nonlaunch, stop source and sanitized outcome.
Never synthesize activation. Use barriers for activation and binding,
select Start at 6 then the actual notice before stall, check progress
unchanged and drive Tick 2006 with .Rerun. No optional poll or sleep as
evidence. Use an atomic or locked clock shared with the worker. Compile
timeoutMs=8000 on each worker step and populate pool.step_timeouts_ms
from the typed plan as in attempt_watch_host_darwin.odin:333–338.
Assert sample 5, expiry 8005 < 20000. Keep uncapped 20000 separately.
The one-worker fixture with binding cannot certify two-slot ITF replay.

### 2. Drive original inputs end to end

Use witness/input.odin decode_action on each immutable inp. Decode s only
for comparisons. Keep the trace alive through callbacks or copy retained
values. Require a coverage record per trace, index, action, field and
consumer including init, configure, refusals, stutters, duplicates and
tails. Fail on unknown shapes, missing comparisons or unsupported actions.
Keep the portable executable for public traces and decisions. For mixed
traces start the private Darwin witness at init and run every step in one
stable Session with two real slots, private store, independent live/scratch
and fresh replay workspaces and both caches. Reuse public checks at their
original indices. No expected-state handoff or restart at Publish. Preserve
the existing take-only test as an additional probe. Where a native call
combines steps, use the real component seams and separately check the
combined call with ordered journal visitor or process barriers.

Compare every field of both State, Slot, Head and Row declarations,
including oldA, candidate, read confidence, receipt, clock partitions,
session, sequence, permissions, counts, sets, causes, next mode, ledger,
cursor and ordered bytes. Retain raw native results alongside mapped
values. After each selection verify before/after images and attachments
via watch_fold_record, runstore.replay_watch and fresh rebuild_watch or
recover_watch with the production visitor and window validator. Check
identity, generation, digest, revision and cursor validity, receipts,
engine encodings and active keys. Check unchanged prefixes on refusal.
The portable rs.rebuild comparison alone cannot prove selected blobs.

* Drive Claim, receipt publication and consume_start with actual live key,
  dispatch revision, current owner, grant, cancellation, terminal, clock
  and remaining time observations. Replace replay/main.odin:499–510
  constants and label-based publication. Test lost owner, failed receipt,
  stale stamp/grant, visitor, orphan, valid receipt then duplicate. Count
  spent permission, physical begin and observed Start separately.
* Epoch ingress must check the typed Liveness Heartbeat request including
  next ID, key and sequence without applying it. At 14 after collection
  producer=collected=1 and progress=14. Only session_open at 15 selects
  Heartbeat and advances heartbeat and ID, leaving stall due unchanged.
  Keep Inactive, Stale_Key, Stale_Generation and duplicate/gap Bad_Sequence
  probes inert. For Epoch_collection_gap_run step 20 inject the decoded
  forward gap into the real ring. Check watch_collect_output refusal on
  a separate identical prefix and watch_poll_slot on the intact case.
  Require Complete/Lost at 14, revision 14→15, Ambiguous, evidence false
  and no progress. Direct admission cannot stand in for collection.
* Select Tick, revalidate, call watch_send, watch_command, watch_output,
  watch_delivery and watch_result. Snapshot mailbox fields under one
  lock. Check selected Nudge_Result and line.pending independently before
  and after clear. Answer_run step 15 must reach Publish. Heartbeat 10,
  debit once at 2006, due 4006, one matching take then refusal. Output
  2007 and B completion for one unit can precede Progress. Answered still
  owes one receipt. Wrong binding/ordinal and duplicate callbacks grant
  nothing. Delivered or Failed at 2008 selects one Superseded, no refund.
  Test result before B too, callback before collection and later output.
  Pending Tick 3006 is inert. Unknown including lost reply after take
  fences with Stop_Attempt even after Answered, no resend or successor.
  Unsent timeout gives Failed then rerun without progress. Unanswered
  Delivered 2008 gives grace 4008. Test 4007/4008/4009 independently,
  including delay 1 and nextTick 5007 at 4007, handover at and after due.
  Retain every ±1, equality, coincidence, loss and regression clock case.

### 3. Select and recover

Stage actual immutable blobs and watch_prepare_delta without swapping the
current fold. Check unrelated digest/attachment and sibling swap denial,
cancel against predecessor, no append, acknowledged selection, and lost
acknowledgement on either side of rename. Both live with notice give
model revision 10. Stage 2006 leaves 10/N=0. Predecessor remains 10/0,
successor 11/1. For Unknown_Commit verify caller Unknown, invalid cursor,
no send and stale cursor refusal. Use real package-local runstore injection
(cuts_test.odin:76,436 and window_store_test.odin:185,199). A process death
has no caller result. Never relabel a successful append as Unknown.

Read twice with visitors, compare actual digests against candidate and
predecessor, reset confidence on mismatch. Neither read installs a cursor.
Fresh rebuild and mandatory Recover with open dispatch select Ambiguous
at 11 or 12 respectively absent higher priority. Reopen again with identical
frozen stamp. Check acknowledged publication only for current authority.

### 4. Join, confirmation and suffix

Preserve the direct projection probes. Also run watch_settle itself on
a separate matching real pool job through retirement, including last
pending notice/output. Save watch_join_stamp before join. Require spent
right, matching started ring and intact evidence, retired matching token,
Interrupted_No_Tools, clean cancellation, exact route, owner, grant, epoch,
job-scoped stall stop and fence. Check watch_project_interruption before
and after join. Remove each fact individually including exit, join,
retirement, effects and real pending, duplicate or unknown delivery.
Require no authority on refusal. Preserve ordinary Map_Job results.

* Pair definitive Stop_Confirmed or Complete with eligible Usage on the
  old key, same route, sample, unbound session and teardown, consecutive
  IDs. Tamper each of these six relations independently. Select replacement
  only with safe effects, eligible next mode, fresh authority, allowance,
  time and funding. Reject a charge-stripped candidate in actual fold
  without head change. Denied missing join with unknown accounting selects
  Watch_Meta, Uncertain, no Usage or replacement, then Complete/Lost,
  Ambiguous, old key uncertain and pending. Cut after metadata and recover
  Ambiguous. Probe inconsistent definite cost on denial separately.
* Valid proposal 8004 resampled at 8005 withdraws replacement. Inspect
  Watch_Meta with both confirmation and absent Usage at 8005 followed
  by definitive Complete/Timeout, R=0, decisive key excluded from uncertainty.
  Test a cut between revisions, checking the still-dispatched key and
  already settled usage independently. Race cancellation and root timeout
  against the pair. Check priority and any subsequent suffix separately.
* A frozen interruption permits accounting only. An interrupted job lacks
  turn_completed, required by watch_job_usage_copy (flowrun/run.odin:151–164,
  usage.odin:72–77). Keep physical absent cost. Separately exercise the
  original seven units with independently established definite eligibility
  through watch_suffix_select/read. Do not attribute that cost to the
  interrupted peer. Require next-ID Usage, +7 active once, unchanged
  retired totals, terminal stamp, cause, cursor and ordering through two
  fresh opens. Check wrong route, missing Start, lost evidence and unresolved
  debit before projection. Distinguish idempotent watch_frozen_account,
  Invalid duplicate selection and Corrupt duplicate/conflicting chained
  physical read using the Refill duplicate probe. Freeze_run's second
  Corrupt observation belongs at the physical read. Keep all three checks.

### 5. Refill and ledger

Extend wp_observe_refill and its visitor to inspect the actual selected
operation including Poll, Stop, zero-issue Reserve and metadata. Verify
input route, session, mode, teardown, key and engine ID before selection.
Do not equate proposed Send_Nudge with permission on budget denial.
Locate decisive Timeout by key, never closed[0]. When A wins replacement
and B times out, require A's lower-serial Reserved successor Unlaunched,
B Failure/Timeout and full sorted closure. Reverse the order. Inspect
intermediate metadata, old Usage and terminal images even when worker
scans skip them. Refresh keys from issued[0] on rotation.

* Static n=3 c=2 L=3 waits then Step_Limit, 4 admits item 2 beside A but
  cannot join, 5 joins once. Retain width one, full group short/exact/
  surplus and inside-group debits. At I=3 L=4 race last item and nudge
  both ways, no provisional serial on refusal. Race rerun and handover
  for cap 1 both ways, Restart_Cap before Root_Limit, definitive exhausted
  stall Timeout after settlement.
* Window n=2 L=3 refuses source, 4 joins without extra debit, 4 with
  N=1 stops before join, 5 funds both. Empty I=2, one item separately,
  cancellation at refill and duplicate join Idle. Rotate pure Reserved
  join twice, same serial and ordered output, new attempt/reservation
  revision, zero dispatch epoch and issue debit despite Recover.issued_count.
* Hold item zero through 8/254 drains. Check helper bounds 2 through
  mode maximum, reject 9/255 before arithmetic. Require last join serial
  and I 10/256, N=R=0, 8/254 launches, one reported zero, units 28/32131,
  zero uncertain, ordered bytes and sink. Rebuild twice before Dispatch
  and Complete and verify both caches.
* Verify launched = pending + reported + unreported, zero within reported.
  Exercise B then A and reverse, absent old settlement and pending successor,
  stale completion against changed live key, fresh-ID equal Idle and
  conflicting Usage_Conflict from immutable retired images, unknown pending,
  exact u64 max, engine Usage_Overflow, refused retired addition unchanged
  and flagged aggregate overflow. Keep all native maxima and invalid vectors.

## Disagreements that block acceptance

Clock_claim_equal_run requires zero successful takes at 4006 and Failed.
In attempt_watch_live_darwin.odin:75–143 watch_command sets taken under
lock without a clock. Timeout-first revokes, while dequeue-first can
give Unknown without callback. This is a source conflict, not evidence
of a physical late write. The mail-deadlines control alone cannot settle
it. Run bounded barriers at 4005, 4006 and 4007 in both valid lock orders,
including a pre-due take with lost reply. Invoke the real hook unfiltered.
Count hook takes, adapter acceptance, physical writes, callbacks and
selected receipts independently. Never substitute a downstream unsent
failure for zero takes. If reproduced, retain the red trace and route a
separate production design for deadline validation at dequeue under the
same synchronization with a callback-safe clock, fail closed on loss,
no reissue and independent pre-write protection. No waiver here.

Likewise keep open any unsafe projection, impossible same-job cost claim,
unexpected selected denial/usage, or old field that cannot be demonstrated
at its specified boundary. Component probes cannot close an end-to-end
conflict. Report the earliest divergent action, raw evidence, competing
requirements and responsible boundary for separate review.

## Coordinator acceptance on the reviewed revision

Use the command forms, wrapper, limits and evidence rules in
[coordinator acceptance](watchproof.md#coordinator-acceptance). Preserve
both exhaustive safe checks to closure, all six Delivery and four Refill
canonical refutations with witnesses, budget safe, Refill.lean and all
earlier proofs, progress cuts, TypeScript budget, Miko and native gates.
Keep the original Rust 65 + 80 Delivery and 32 + 80 Refill corpora,
24 steps seeded 12345, plus separate amended and additional runs. Start
with the four supplied traces, then every original and new path. Minimize
reproduced failures separately, replay before and after, check minimized
regressions into tests without replacing original evidence.

Use private canonical NOKO_WATCHPROOF_SCRATCH and a Darwin runhost test
binary built with NOKO_WATCHPROOF_REPLAY=true, one test thread and fatal
bad memory. Require the exact original 17 names from wprun3 and all
successful, then separately enumerate additions. Select with -tests: per
process. Keep watchproof_delivery_take_witness with
NOKO_WATCHPROOF_DELIVERY_TAKE_ITF on take traces. Add
runhost.watchproof_delivery_witness using NOKO_WATCHPROOF_DELIVERY_ITF
and keep runhost.watchproof_refill_witness using NOKO_WATCHPROOF_REFILL_ITF,
one original path per invocation. Also run the public replay executable
with its trace paths. Require full field coverage and zero unresolved
differences. A source check excluding test files cannot establish execution.

Keep cuts.py with --cli, --driver and --scratch and native.py:423–503.
At watch_delta_synced and watch_before_send require N=0/1 respectively,
one start, zero steers, two process reads before recovery. Check after
write, callback, result selection and lost acknowledgement, no resend and
selected result once. At watch_after_join before append require R=0,
one old pending start and Ambiguous. After replacement before Dispatch
require R=1, settled old key, Reserved, missing/substituted grant denied,
correct takeover rotation and one fresh start (two total). After successor
Dispatch before consume require Ambiguous and zero successor starts.
Cover initial Reserve/Dispatch, receipt, consume and start boundaries.
Use separate processes for both reopens and independent peer exit, join,
start and write observations. Missing barriers remain open. Keep every
old timeout, substitution, corruption, sibling swap and ordered window case.

Retain all eight mutations.py anchors, consumers and first mismatch fields.
Require passing baseline, one anchored edit in isolation, successful compile
and expected first action/field divergence. No credit for unrelated failure.
Use scoped package and importer checks, vet, safety, allocation rollback,
applicable address/thread sanitizers, dependency and mode checks. Use
-o:none except release. Keep owners stable through join, check allocations,
wipe and release once, close descriptors and reap all children on failure.
Resolve the AGENTS build root before isolating HOME and temporary variables.
Keep generated traces and binaries under .raven.

Only the coordinator runs checks. Record commit, exact command, input and
transitive import digests, options, tools, Raven pin, engine, seed, bounds,
state count, final exit and complete log path. Reuse only identical passes
with intact logs. Keep current consumer replay separate. Two heavy slots
globally, 180 seconds per search, no repeat of a timeout at the same limit,
one isolated retry for system kill. Preserve native no-verdict evidence,
Rust-first refutation and Veil readiness. Java only for one named model
after documented native no verdict with immediate teardown. Missing engines
or incomplete logs leave gates open. Independent review precedes acceptance.
Reserve the complete suite for final integration once.
