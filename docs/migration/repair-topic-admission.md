# Current topic authority for local agent sends

Design for L1 and L2 of parity-topics.md:134–135, base
`12071de5801000a7d695dcb96b3fb52a2e8bf310`. Await independent design review.
No earlier design or review files were present. This concerns the ordinary
agent branch of send only. Leave signed inbox routing, specialist and mesh
launch contracts, schedule J3, board changes and central findings open or
unchanged. Both defects are in Noko. The absent decisions precede the agent
adapter and require no change to a pinned dependency.

## Reproduction

From the clean base with inherited internal roots, release variable unset,
ran `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 build:noko-check --report .raven/completion/baseline-build.json`.
Exit 0, build only, zero checks. Complete log
`.raven/checks.34nwfpv3/builds.log` (resolved path in the report). The
linker warned about a duplicate hako SQLite library.

Two foreground `mise exec -- python -B -` probes used .raven/check/noko,
a new private HOME, cwd and agent directory per case under a private
odin_paths run, and tests/delegate_agents/fake.py as executable claude,
scenario gate with release file already present. Each log records full
arguments, exits, stdout, stderr, fixture argv/PID and stdin. Model values
were synthetic per-run inputs. For each case run topic create side, use
topic show with the explicit local topics directory, bot 1 and topic:side
to inspect state, and use the explicit local write consent of
tests/topiccli/cli_check.py:79–87 for pause at expected 1 and resume at 2.
Send "say it" with --authorize-launch, --agent claude-code, fixture
--executable, --home, --model and --topic side. Count argv records, then
read drone list and topic show independently.

* `.raven/completion/probe2.log`, exit 0 for the reproducer. L1 paused
  before --local. PID 33001 answered and the drone completed at Paused 2.
  Expected refusal before insertion and zero starts. L2 held an exclusive
  flock on drones/host.lock as a queue barrier, sent --detach, observed
  Queued, paused, released the lock and ran send --serve --once. PID 33027
  answered and the row completed while still Paused 2. Expected fenced
  withdrawal and zero starts. These are product failures despite command
  exits 0. The earlier probe1.log wrapper exited 1 on a read-only zsh
  variable and is excluded.
* `.raven/completion/probe3.log`, exit 0. Without pause each route completed
  with exactly one fixture invocation. Repeating L2 with pause **and resume**
  before releasing the barrier also completed once (PID 37195, Active 3).
  Expected stale and zero starts. The barrier simulated host presence.
  Real host restart, held-worker races, mutations and proofs remain to run.

## Causes and contract

* L1. odin/delegate/parse.odin:225–240 checks explicit consent. In
  odin/cmd/noko/delegate_darwin.odin:438–484 the route, model, paths and
  host are checked. Lines 502–522 only copy a canonical topic string.
  send_direct:560–594 takes a run lock, commits Starting and calls
  start_slot:267–289, where line 284 starts a thread without a policy read.
  Neither that lock nor the board serializes topic edits. Add locked
  admission before insertion and locked authorization at actual thread
  start. Regression **paused_send_direct**.
* L2. send_hosted:626–649 commits Queued and can return a receipt.
  odin/delegate/store/store_darwin.odin:35–58,289–315 stores launch data
  without a binding or consent witness. claim:361–388 advances by ID and
  state alone. claim_into:751–769 owns the run lock but carries no original
  revision or current permission to start_slot. Add atomic evidence at
  enqueue, a guarded claim and the same final guard as L1. Regression
  **paused_send_claim**, including restart and resume.
* The existing checks are correct but incomplete. tests/app_topics/check.py:
  125–169 starts before pause. tests/delegate_agents/check.py:500–547
  covers hosting in a pristine home including alpha. Neither exercises
  these orders. Retain both. Follow noko-topic-control.md:61–73,141–149,
  noko-topic-repository-policy.md:95–117, noko-topic-delegation.md:20–32
  and noko-delegate-agents.md:78–117,369–383. In particular a pause after
  start does not undo that start.

For a bound request every accepted insert, claim and worker start requires
the same private instance, MainBot, canonical topic, exact current revision,
Active lifecycle and exact valid local grant. At start require committed
Starting, the run lock for this ID, no cancellation and no prior start.
Only a successful worker creation counts. Once started, a later pause can
commit without waiting for completion. A refused operation starts nothing.
An unchanged eligible request with available resources and a successful
claim and spawn starts exactly once. This is conditional progress, without
a fairness or process survival assumption.

## Production changes

1. Add odin/cmd/noko/delegate_topic_darwin.odin and wire it into
   delegate_darwin.odin. Keep the parse split, consent, configured model
   resolution, validation and detach host prerequisite in their present
   order. Take the bot from topiccli.LOCAL_BOT (local.odin:9), the topic
   from q.topic including default topic:general, and the instance from
   process HOME. Use the trusted app walk of open_home:78–110 and sibling
   topics as in topic_darwin.odin:81–104. Verify ownership, privacy,
   no symlink and distinct directories. On every boundary reopen by name,
   compare the named drone directory to h.fd and the app and topics device
   and inode to the binding. Reject a replaced directory even if copied
   with identical bot, slug and revision. Revalidate named identities
   inside the lock. No authority from agent HOME, cwd, board, title,
   receipt, repository sync, supplied revision or serving generation.

2. In odin/topics/store/store_darwin.odin factor the locked read behind
   with_policy:356–380 into a shared internal operation. Preserve its
   current missing behavior for signed callers. Add a scoped local read
   delivering either the real Scoped_Policy or a distinct **pristine**
   result under the same shared directory flock (begin:140–160,
   load:216–249). Only a checked absent image with unbound state qualifies.
   Distinguish that while loading, before tp.get:300–306 in topics/apply.odin
   collapses both missing cases. For first admission the trusted walk may
   create the private directory needed for locking. Never seed a policy,
   publish an image, call admit, or add activity. Only local create and
   reviewed default initialization may seed General (local_darwin.odin:
   24–59). Permit offline labels including general and alpha only with
   explicit launch consent and positively pristine storage. Persist this
   distinct mode and directory identity. Reopen without creation for
   claim/start. A newly bound store invalidates pristine evidence, and
   bound evidence can never become pristine. A missing target in a bound
   store requires explicit creation. No fallback on a failed lookup.
   As in signed delegation, the trusted filesystem excludes hostile
   erasure or replacement of all history. Do not infer previous binding
   from drone rows or manufacture Active for an empty store.

3. Add a pure typed decision in odin/delegate/topic.odin. Zero means
   refusal. Check scope and bot, then exact revision before lifecycle
   (topics/apply.odin:259–269), then grant. Return distinct stable reasons
   topic_wrong_owner, topic_missing, topic_stale, topic_inactive,
   launch_grant_invalid, topic_busy, topic_unsafe, topic_corrupt and
   topic_unavailable for IO, with allocation failure distinct. Preserve
   actual lifecycle and revision as separate observations. Fresh Paused,
   Settled, Archived and Snoozed even past deadline are inactive. An older
   key after pause is stale with observed Paused, after resume stale with
   observed Active. Reject any revision change, including an edit that
   leaves lifecycle Active. No automatic refresh. Use existing usage
   refusals for absent consent, runtime exit 1 with reason for denied
   sends, and stored reason in status for asynchronous denial. A detach
   receipt only acknowledges queue acceptance.

4. In odin/delegate/store/{store_darwin,topic_darwin}.odin add a private
   STRICT launch evidence table keyed uniquely by drone ID. Keep the
   positional Launch, Record, existing insert and public projections
   compatible. Bump user_version to 2 so old openers reject new queues.
   Under BEGIN IMMEDIATE recheck application ID and schema version,
   create both tables for fresh DBs or add the table to recognized v1 on
   writable creation, atomically update version and roll back on error.
   Allow v1 reads and cancellation without inventing evidence. Reject
   foreign/unknown schemas. Drain old hosts before upgrade. Never backfill
   old requests. Keep generic non-send inserts working without authority
   to launch from this queue.

   Add an authorized insert that shares the existing overlap and row SQL
   and writes the evidence in the same transaction. Store a versioned
   exact snapshot of ID, local operation and explicit consent, mode,
   app/topics identities, bot, canonical topic, revision for bound mode,
   agent/route, resolved model, access level and source, executable,
   agent home, cwd or generated-work intent and resulting path, prompt,
   deadline and direct/hosted/detached choice. Use checked fixed-width
   encodings for unsigned identities and exact length-aware comparisons.
   Exclude mutable progress and claim time. Keep private fields out of
   output. Compare current row and launch columns against that snapshot
   and the initially selected evidence, including ID, with validated
   ranges before conversion. Recheck delegateagent.check (agent_darwin.odin:
   140–171) using original empty-work intent before creation, validate
   executable and supplied directory identities captured at admission,
   and retain all adapter checks. Reject a missing, changed, revoked or
   malformed grant. The local grant is this one authorized request, not
   a reusable signed delegation. request_cancel:462–485 withdraws queued
   work or sets cancel_requested on Starting. Either revokes permission
   before start. Do not add a new public grant issuer or infer consent
   from an executable. Test revocation independently of a topic edit.

5. Put reusable guarded insert, claim and start operations in
   delegate/store/topic_darwin.odin using topics/store and the pure
   decision. Compose path checks and the synchronous start callback in
   cmd/noko. No dependency from delegate on IO or from store on cmd,
   adapter or flowrun. Retain the existing host lock when applicable,
   then take the per-ID run lock for direct/claim, then shared topic
   lock, then a short drone SQLite transaction. Hosted enqueue needs no
   run lock. A preliminary queue read only selects the target, finish
   its statement before locking topics. Reread and compare inside the
   transaction. Never acquire topic or run locks from a drone transaction.
   Use bounded/nonblocking contention, no board lock. Pause takes the
   same topic directory exclusively via apply/default apply. No wait for
   output, signals, agent IO, ticks or join under either short lock.

   * Insert Starting or Queued and commit under the scoped callback.
     Refusal leaves no row, announcement, receipt or work child. Keep
     direct announcement and signal handling after commit. Hosted wait
     and detach behavior remain unchanged.
   * In claim_into check current evidence under the lock before the
     Queued CAS. On a definitive denial use the existing Withdraw event
     to Cancelled with precise reason atomically while still Queued.
     Handle missing legacy evidence this way too. A racing cancel or
     withdrawn row wins unchanged. Release the run lock, report Settled
     only on recorded refusal. Busy before claim leaves Queued and
     returns Contended with a distinct topic_busy diagnostic (bounded retries
     for --once, continuous host keeps polling as today). Surface
     actual storage failure, never spin on a poisoned head or run locally.
   * After committed Starting, prepare the owned turn outside the policy
     lock. Reacquire the shared scope for **both** routes and BEGIN
     IMMEDIATE to serialize with cancellation. Compare the stored grant,
     current row, cancellation flag, prepared inputs and current policy
     again. Within this callback create any necessary private work child
     and execute the sole thread.create_and_start_with_poly_data call
     before unlocking. This is the launch linearization point for L1/L2.
     A check returning a boolean to an unlocked caller is insufficient.
     If pause commits first, deny. If the shared lock wins, pause sees
     Busy until release and can then commit while the worker is held.
     End the read-only reservation immediately after spawning. A live
     worker remains owned even on a late unlock/transaction error. Report
     the error, stop and join safely, never retry a spawn.
   * On pre-spawn failure end short transactions before refuse_start:
     257–262. Settle Starting once as Failed_Error with precise reason,
     or Cancelled for cancellation, release all copies, child if created
     and run lock. Preserve Unrecorded on failed settlement and owner-lost
     recovery to Unknown. Never requeue. Keep status, list, follow,
     cancellation, revocation and signed reads independent of this guard.

## Tests, proofs and controls

* Extend tests/delegate_agents/check.py with mandatory paused_send_direct
  and paused_send_claim cases in its existing CASES runner. Keep existing
  selectors and cleanup verdicts. Use private homes, configured synthetic
  inputs and the held fake with custody and bounded joins. Test --local
  even with a host present, implicit direct, hosted wait, detach with and
  without host, and restart. Gate claim by filling all host slots with
  observed held workers, observe the target Queued before editing, then
  release a slot. For restart stop and reap the saturated host with a
  detached row still queued and reopen via --serve --once. Count starts
  by target fixture, independent of filler workers. Exercise pause alone,
  pause/resume before claim, fresh resubmission, and pause after start.
  Check exact exits, state, reasons, zero denied fixture argv and worker
  callbacks, no active leftovers, fresh single completion, lock reuse,
  unchanged board and policy bytes/history between deliberate edits,
  readable status and working cancel under inactive policy.
* Extend selected tests in odin/delegate/store/store_darwin_test.odin
  (test_one_claim_out_of_two, test_cancel_and_withdraw and failed-copy
  cases) and odin/topics/store/local_darwin_test.odin with helpers, keeping
  all inventory counts. Drive real transactions and separate descriptors
  at deterministic barriers after insert, after claim, and inside the
  final callback. Prove exclusive edit is Busy there and succeeds after
  release. Test mismatched bot and copied owner, missing and malformed
  evidence, v1 migration/rollback, revoked executable and cancellation,
  topic creation during pristine queue, missing bound topic, General,
  unsafe, busy, damaged and unavailable stores, stale active edit and
  every inactive lifecycle. Include failed persistence, no child and
  successful next request. Use no production environment bypass.
* Preserve odin/cmd/noko/delegate_serve_darwin_test.odin:158–200,290–351
  unchanged. Its raw rows lack a topic and deliberately fail eight turn
  copies or hit a blocked folder. Factor lock handling and the real
  prepare/blocked-path refusal path so these tests still exercise them.
  Keep a single claim_into implementation, including the run-lock,
  result mapping, prepare_turn, work-child creation and settlement logic.
  Pass the guarded claim operation explicitly from serve_real_ops in
  every build. For the existing four-argument unit calls only, provide
  an ODIN_TEST overload injecting the existing raw store claim into that
  same implementation and a start operation that exercises real path
  preparation but cannot spawn. Keep prepare_turn's allocation sites and
  the file obstruction as the actual causes. No fabricated result or
  empty-topic branch. In addition, exercise the guarded operation through
  the same failures with real evidence, plus the legacy-row denial,
  from a scoped delegate_topic_darwin_test.odin selected explicitly by
  the full check.py driver alongside the unchanged three-test gate.
* Extend odin/delegate/proofs/Delegate.lean without holes or new axioms.
  Define binding equality, pristine vs bound, valid grant, ordered edits,
  guarded insert/claim/start and consumed start. Prove accepted bound
  transitions imply exact Active authority, revoked or mismatched evidence
  cannot start, pause-first excludes start, monotone pause/resume fences
  old requests, start-first permits later pause with unchanged count,
  and fresh matching direct and queued sequences reach one start. Compose
  with claim_only_from_queued, never_requeued and terminal_absorbs.
  These are logical results under serialized transitions. Native locking
  and cleanup need independent evidence.
* Extend tests/delegate_agents/delegate.qnt and replay/main.odin. Retain
  every old action, refusal, invariant and witness. Strengthen the
  existing launch action at delegate.qnt:88–97 itself. Add a separate
  pre-worker refusal transition since settle:109–115 requires a launch.
  Extend replay/main.odin:10–29 beyond its current row-only state. Record op and all
  inputs from init onward. Model captured vs current authority, grant,
  lock and cancellation, split admission/claim/start, pause, resume,
  restart and owner swap. Conjoin to safe an independently recorded
  violation flag sampled at the actual increment, no unauthorized claim,
  stale remains fenced and at-most-once. Add named Test runs for both
  orders, denied admission, stale claim, revoked grant, pause between
  claim and start and fresh progress on both paths. The fixed mise loop
  replays only five names. In check.py's full invocation also require
  every new ITF by name under the run's traces sibling and run the
  existing sibling replay executable on each. Missing traces fail.
  Decode exact inputs only, drive actual topics/store edits, delegate/store
  inserts, claim, reopen, cancellation and final callback with counted
  synchronous fake starts. Compare independent observations at init and
  every step including row, owner, revision, lifecycle, evidence, reason,
  locks and counts. Keep existing step checks. Shrink any deterministic
  divergence, retain seed and full log, replay before and after and commit
  minimized regressions under tests/delegate_agents.
* In tests/delegate_agents/mutations.py retain all existing controls.
  Re-anchor M1 to delay the authorized direct insert and let that mutant
  alone use its in-memory grant in place of the missing Starting row
  at final read so D4 still observes one actual launch and an empty DB
  query. Keep wrote_late and all verdict criteria intact. Independently
  remove direct admission and claim authorization. Require the former
  to produce a forbidden Starting insertion (durable failed row) and
  the latter a forbidden claim (Failed_Error instead of queued withdrawal)
  even if the final guard saves the worker. Separately remove the last
  fence on each route at the after-insert/after-claim pause barrier and
  demand an actual forbidden start count. Use the selected store unit
  controls with a counting callback for these last two mutants, and
  require the exact assertion for that callback firing once after pause. Require clean paired cases,
  unique anchors, completed selected jobs and exact observed diagnostics.
  Build errors, missing witnesses, leaks, crashes and timeouts never kill.

Check every allocation including IDs, paths, clones and SQLite copies.
Publish once, free with original allocator, never retain borrowed policy,
ITF or temporary rows across callback/reset. Keep the fixed slot owner,
atomic fields, nil check, join before freeing and explicit descriptor and
transaction cleanup. Inject each allocation failure, including partial
construction. Keep files focused below 1,000 lines. Preserve fatal bad
memory, nil/uninitialized/atomic vetting, address and thread sanitizer
coverage for manual memory and concurrency (including stack-use-after-return
and checked sanitizer link exits). Integrate extra focused probes within
the scoped test driver using scripts/check_modes.py, odin check for vet
and builds only for execution or required compiler evidence.

## Verification and handoff

Use inherited internal roots, verify them before resolving scratch via
`mise exec -- python -B scripts/odin_paths.py`. Use private run temp and
HOME, reuse installed local Quint tools before HOME changes, no providers,
credentials, windows or alerts. Leave ODIN_CHECK_RELEASE unset. Keep
traces and binaries under .raven. For focused iteration use
`mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:delegate-agents`.
Reuse unchanged evidence. On the sealed commit run the complete slice once:

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:delegate-agents verify:topic-control verify:topics verify:topic-delegation verify:topic-repository-policy verify:app-topics verify:tui-topics verify:specialist-serve verify:mesh-drone-ops verify:safety
```

Record commit, inputs, commands, complete log paths and final exits.
No partial log passes. Keep package checks and shared harness untouched.
Freeze collisions for replanning. Coordinator owns full integration.
Astra designs, Sol implements, independent Antigravity Gemini 4 Neon
reviews design before edits and implementation at the checked commit.
Medium effort, both Codex speed modes disabled. Missing review stays open.
