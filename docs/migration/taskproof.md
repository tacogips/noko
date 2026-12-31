# Task policy and continuation proof contract

Source baseline `59138034`, survey ranks 3 and 4. This is a design, with both
implementation phases open. Add only under `tests/taskproof/`. Preserve the
existing owners, interfaces, limits, proofs, directed and seeded traces,
mutations, negative fixtures and process gates. No change to scheduling,
validation, production policy or signature algorithms.

## Evidence to retain

* `odin/taskcommand/proofs/TaskCommand.lean:126–233,422–465` proves latest
  record, malformed history, report and grant-origin rules. `TaskRun.lean:124–225,260–275,344–445,526–594`
  covers admission, settlement, publication, ticket custody, unique spends,
  delivered suffix entry, fenced save and publish, and inert observation.
  Its successor relation assumes binding, live ownership and serialized writes.
* `tests/task_command/{TaskCommand,TaskRun,RunCustody}.qnt` already assert
  clear acceptance, one close and ticket/report conservation. Keep
  `answer_has_no_start_authority_run`, `full_rerun_run` and all seven
  `successor_*_run` cases (race, inferred approval, host, entry, expiry,
  unknown and rollback). Custody `safe` equates sends and accepted, with
  one entry. `run_replay/custody.odin:142–202` supplies fixed facts and
  "next". It cannot distinguish a saved intermediate ordinal or a durable
  receipt whose reply was lost.
* `odin/taskcommand/run_policy_test.odin:29–306` checks zero, refusal
  precedence, budget-independent history, last cost, runner exclusion,
  rejected/accepted order, stale execution and retry charging.
  `odin/taskreconcile/local/task_run_darwin_test.odin:548–839` checks
  projection, 49/50 ms, stale ordinal, rollback with unchanged rows, one
  causal stop, no owner loss, retained warning and rerun. Keep
  `odin/workhost/guard_darwin_test.odin:201–end`, including nested and
  queued interruption, clock regression, cancellation and report-only limits.
* `odin/taskcommand/run_successor_test.odin:7–40` already asserts exact
  fit, one over and refusal conservation. `odin/taskreconcile/local/task_run_successor_darwin_test.odin:10–48`
  checks commitment substitutions, issue, expiry−1 ns, expiry, before issue
  and missing writer gate. Extend through consumption, not another digest test.
* `tests/catalog_lifecycle/native_work.py` already counts the race winner's
  one entry and sink versus zero for the loser (233–260), checks expiry
  and late predecessor (303–369), projection and guarded receipts (398–710).
  `check.py:872–948` checks eight successor cuts, active claim on uncertainty,
  refusal of expired reconciliation and observation without resend.
  `tests/task_command/process.py:1189–1217` checks effect 7, two spend rows,
  release and one receipt. `native_repeat.py:10–end` checks independent
  human repeat, partial/foreign/missing evidence and application mismatch,
  generations [1,2] and decisions [start,rerun]. Reuse these physical
  witnesses. Neither fresh judgment production nor director execution is
  established here.

## Phase 1 — independent specifications before Odin

Add `Accounting.lean` for the changed history fold still missing from
`task-enforcement.md:98`. No second custody theorem. Use arbitrary lists and
natural numbers capped at U = 2^64−1. Prove the following against declarative
definitions, without axioms or admits. Export boundary examples as exact
decimal data for replay, never through floating point.

1. `meter_exact` equates the fold to min(U, sum of last values per nonempty
   execution ID **within each attempt**, then across attempts). Keep the
   known bit separately, conjoin it through sums. Empty ID poisons knowledge.
   A missing last value replaces a known one. Preserve known lower bounds.
   Use nonempty prior costs first, otherwise settled execution fallback for
   absent/null/empty costs. Include suspended history and missing timing.
   `meter_monotone` requires retained keys and nondecreasing final values
   with fixed measurement source and sound history. Append alone fails for
   [x:7,x:2]. Count only typed proposals, exclude exactly bound runner Starts,
   mark malformed/unbound rows unknown. Prove prior/current partition counts
   each once.
2. `headroom` gives two increments iff each nonnegative counter is at most
   max(i64)−2. Candidate charges prior attempts, retryable terminal failure
   adds one saturating, successful completion does not. Enabled hard limits
   trip at ≥ including zero, even with missing facts when the lower bound
   suffices. Prove refusal preserves state and counters. Keep the precedence
   of `run_decide.odin:64–99`, including exhausted before missing.
3. `history_exact` projects every ordered judgment, including repeated
   references and two gates sharing one execution. Per gate, visits trip
   strictly above limit. Accepted resets rounds and incompleteness. Rejected
   or needs_work with same known identity extends the run, change starts at
   one, unavailable resets and marks incomplete until acceptance. A subsequent
   proven run still trips at ≥ while missing remains. Include zero threshold
   on known zero. Prove Candidate convergence projection unchanged by adding
   budget on identical history. Only the zero-prior Candidate permits empty
   history under convergence. Report/Human append current ledger once.
4. `fresh_clearance` requires unique root execution IDs, correct step and
   latest completed execution for each required latest judgment, with all
   other completion predicates held fixed. Preserve historical Human rules.
   `projection_agrees` relates assessment to ordered persisted gate results,
   canonical distinct violations, missing facts, state and stop decision in
   the abstract successful write. Denied or rolled-back writes preserve the
   prior snapshot. SQLite agreement needs phase 2.

Add three finite Quint modules with `init`, `step`, `safe`, named
`*_run` witnesses and the named negative properties below. Record `op="init"`
then the operation and all independent inputs in each post-state. Each
`noX` denies the indicated reachable observation, requiring its own
counterexample. Assert safety independently of transition helpers. Use
disjoint fixture branches, phase-local input tags, canonical inactive fields,
two competing identities and idempotent terminal/reopen loops. Target <10,000
reachable states **per module** including input tags. Split independent
branches if needed, never cap search depth or remove a boundary.

### History.qnt

Select first, scheduled rerun, report or human review. Use gates g/h,
executions e/new, findings A/B/unknown. Append from the finite histories
below, assess, attempt commit or rollback, reopen. Compare the complete
assessment and committed projection against the list specification.

* `noFirst` admits ready 1/0 → running 2/1 with attempts 3 and visits 2,
  then empty completed report → needsDecision 3/2. `noPrior` denies the last
  unit already spent. `noSolo` denies two visits at limit 1 on scheduled
  4/2 with and without spare budget, one visit passes. `noRound` trips
  A,h:A,A at limit 2 for g, unlike A,B or A,pass,A. Include unknown,A,A.
* `noOrder` distinguishes reject g, accept h, accept g on e from the
  reverse with otherwise clear facts (succeeded versus needsDecision).
  `noRepeat` retains both g visits even at limit 1. A later completed new
  without matching judgment, duplicate execution ID, missing prior outcome
  and corrupt ledger cannot clear. Check human refusal unchanged.
* Use separate scalar cases for disabled, zero, below, equal, over, unknown,
  maximum and overflow for each legal limit, duplicate costs and proposal
  bindings. Represent extremes by tags expanded to exact native inputs.
  Reject wall/stall beyond max(i64) div 1,000,000 and invalid monitor
  intervals. Keep unsupported, unavailable and exhausted distinct.

### Interrupt.qnt

Two contenders for one remaining attempt, one delivered owner, prefix
ordinal 0/1, pending result, progress anchor, warning, interrupt pin,
stop proof, lease/cancel state, committed outcome and reply. Interleave
renew, progress, sample, stop, cancel, lose, settle, rollback and reopen.
`noLast` admits exactly one. `noIdle` renews at 49 then stalls at 50 ms,
where committed progress at 49 instead resets idle only. Use interval 10,
local versus unmonitored, 49/50/51 and regressing wall or tick. Floor
nanoseconds to ms, take the maximum valid lower bound including stored
elapsed, require both clocks for knowledge. Include queue and nested prefix.
Lease equality is expired. No sleeping to simulate a boundary.

`noLate` pins an interrupt before late output, rejects stale ordinal,
session, attempt, fence, pin, backwards time or changed prefix, then accepts
only a stopped, freshly owned revalidated observation. Recheck captured
cause and unwind, including idle overtaken by hard wall. `noAction` crosses
both escalation flags with each action. Hard always yields Failed/failed,
budgetExceeded, exit 1, one stop. Idle fail gives Failed/failed, stalled,
1, one stop. askDirector gives Failed/needsDecision, stalled, 1, zero stops.
Warn alone gives Not_Terminal, retains evidence across progress and blocks
clearance. Completed report-only hard exhaustion gives Completed/failed,
exit 0. `noCut` rolls back final write, then publishes once under valid
ownership and loses reply. Two reopens add nothing. Race cancellation
(owned pending → cancelled) and owner loss (no guard publication) before
each write. Preserve lease_stop precedence, stop-proof recovery and
disjoint guard versus owner-loss evidence.

### Authority.qnt

Track signed source, release, reservation, two distinct frozen proposals,
grant validity, spent source/nonce, destination claim, registration, cursor,
entries, accepted ordinals, receipt and sink separately. Use a disjoint
ordinary human repeat branch. Treat signature verification as an input
boundary, never infer it from approval.

* `noRecovery` fails report before commit, recovers valid pending once
  (.Published, suspended/waiting 3/2, exit 5), then .Observed with no send.
  Invalid or expired pending gives .Refused. Answer q → scheduled 4/2.
  Ordinary Start gives Reservation_Pending. Neither answer nor request grants.
* `noGate` approves then changes one binding or closes before commit.
  Vary store/host, source/answer/manifest, destination, issuer/instance,
  ticket/slot, generation, commitment, nonce, lease, ordered suffix and
  visit counts individually. Check issue included, earlier rejected,
  elapsed negative or ≥ min(TTL,30 s) rejected, wall expiry exclusive,
  at prompt and commit. Keep successor lease separate. A consumed approval
  cannot survive rollback. Fresh approval may retry proven rollback only.
* `noTransfer` races A/B in both orders. Only one .Committed transfer
  consumes reservation, source and nonce together → running 5/3, generation
  two, queued. .Rolled_Back changes no durable rows. .Unknown grants no
  execution or reissue pending inspection. Close after commit preserves
  custody. Reopen queued/delivered/publishing retains claim even on expiry.
* `noCursor` charges prior length + handover, executes [next,last] in
  order from restored variables. Require 2 ≤ prefix < 8192 and
  1 ≤ suffix ≤ 8192−prefix. Exercise (1,1), (2,0), (8191,1),
  (8191,2), (8192,1) at decide_successor only. Keep the real 256-step
  plan bound. Reject prefix, reordered, non-Compose, stale predecessor,
  duplicate save and expired owner. Save ordinal zero as Running, final
  ordinal and successful settlement atomically. Failed report adds no
  receipt. `noLostAck` commits succeeded 6/4 with one receipt and zero
  deliveries after reply loss. Observation twice never resends. Retain
  [next] effect 7 with one live sink as the positive control.
* `noCross` substitutes continuation approval for human authority and
  vice versa with zero entries. `noRoot` requires latest applied human
  full rerun matching attempt/session, evidence and toVersion, reconciled
  latest generation and superseding fence. needsDecision 3/2 → scheduled
  4/2 → running 5/3 → completed/needsDecision 6/4 for human-required root,
  one new generation, one result, no second Start or successor spend.

Keep the app selection and prompt generation checks at
`odin/appscreens/topics/work_owner_darwin.odin:229–310`, grant wiping at
`odin/workhost/successor_darwin.odin:159–192` and source reread, independent
gate and final time check at `odin/taskreconcile/local/task_run_successor_darwin.odin:101–168`.
A pure .Spent or .Grant is distinct from writer refusal before that decision.

## Phase 2 — only after coordinator acceptance

Add `tests/taskproof/replay/` as an external Odin consumer. Decode ITF
strictly. Drive only from inputs and previous actual state. Compare init and
every transition, including refusals, counters, ordered output, full durable
deltas and independent entry/result counts. Fail on missing traces, unknown
operations or mismatches with trace, seed, row and field. Never feed expected
authority, settlement or measurement outputs into production.

* Use taskcommand `assess_run`, `admit_with_policy`, `acceptance_clear`,
  `settle_with_policy`, `settle_live_guard`, `cancel_run`, `run_exit_code`
  and `decide_successor`. Supply real JSON rows and clocks. Check Lean
  examples against the same API. Use taskreconcile/local `run_admit_registered`,
  `run_deliver`, `run_renew`, `run_guard_checkpoint`, `run_mark_stopped`, `run_settle`
  and fresh reads for transactional cases. Reuse schema.sql and private
  fixture patterns. Compare evidence, outcomes, decisions, claims and leases.
* Drive signed fixtures through `run_report_suspended`, `answer_task`,
  `run_successor_source`, workhost `task_run_host_dispatch` and
  `task_run_job_wait`, then `run_observe_successor`. Use `decide_task`
  and foreground execution for repeat. Exercise the actual writer and
  `successor_record_cursor` through delivery and saves. Bind directed
  cuts to existing catalog barrier transcripts and observer/sink counts.
  Never infer an entry from a row. For expired slot consumption inaccessible
  through dispatch, isolate `odin/workhost/taskproof_darwin_test.odin`
  at private `task_run_enter_successor_commit` with a real reserved slot,
  elapsed window and repeat attempt. Keep exact tick equality in Quint,
  since the host reads real ticks. No exported test hook.
* Require first differing observables for mutants dropping prior usage,
  using terminal emptiness at Start, skipping convergence-only reruns,
  reversing or collapsing judgments, accepting late output, selecting by
  escalation flag, omitting prefix charge, swapping suffix order, crossing
  authorities and resending observed receipts. Keep existing mutants.
  A compile error or unrelated failure kills none.

## Coordinator acceptance

Use one reviewed `python3 -B scripts/migration/formal.py group GATE` for
compatible parts when registered. No taskproof group exists at baseline.
Follow `proofreuse.md` and the reference match/seed arrays. Keep searches
out of group configuration. For uncovered parts prefix each command below
with `python3 -B scripts/migration/formal.py`. M is each new model path,
N each listed no-property of that model. DIR is fresh per model under .raven.

```
raven lean prove tests/taskproof/Accounting.lean
raven quint check M
quint test M --backend rust --match '_run$' --seed 12345 --out-itf DIR/{test}-{seq}.itf.json
quint run M --backend rust --invariant safe --seed 12345 --max-samples 1000 --max-steps 60 --n-traces 1000 --out-itf DIR/run-{seq}.itf.json
raven quint verify M --invariant safe
raven quint refute M N
```

Require every directed witness, exact trace counts and successful proof,
check and simulation before search. Confirm `raven veil install --check`
ready. Automatic Veil includes definedness. Require exit 0 holds safe,
each refute exit 0 violated N with matching witness (Rust first, seed 42,
20,000 × 60, then exhaustive Veil). Exit 1 opposite verdict, 2 usage/config,
3 no verdict. Missing engine stays open. Two heavy jobs globally, long last,
180 s per search. Never repeat timeout. Retry system kill once alone.
Only one named model after native no verdict may use Java with recorded
justification and teardown. Keep original evidence.

Preserve old 12345/5162887 seeds, 50×30 per seed for both command/run,
custody 50×40 at 5162887, all named runs and regressions. On changes key
proof reuse by source, transitive imports, options, tools and Raven commit,
require intact successful logs. Recheck stale inputs and replay separately
against current consumer. Record revision, redacted command, engine, bounds,
states, seed, exact exit, complete log path and cleanup. Partial logs stay open.

Resolve the AGENTS private build root before isolated HOME, use private temp
and offline fixtures only. Keep traces and binaries under .raven, retain
minimized confirmed regressions under tests. Check allocations, release each
owner once, copy escaping borrows, check SQLite cleanup, drain and join before
freeing. Preserve check modes, fatal bad-memory tests, safety, package,
sanitizer, importer, mutation and all task-enforcement and native-completion
gates. Coordinator owns review and final integration. No physical durability,
clock trust or join proof follows from the finite models.
