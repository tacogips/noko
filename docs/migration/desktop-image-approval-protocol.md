# Desktop image approval exchange proof

**Invariant.** After initialization and every labelled edge, all positive
decisions, forward starts and disclosures for the protected request lineage
belong to one exclusive owner history. Each operation has one issued binding,
at most one durable burn and at most one outstanding exchange. Every forward
start spends fresh permission for exactly that actor, operation and effect.
Neither a committed write nor a delivered acknowledgement alone proves a
start or a successful observation. Each submission kind has at most one
dispatch and start. At most one private receipt can cross the release
boundary, for the exact irrevocable reservation, after an entirely certain
prefix. Loss never restores authority. A failure after disclosure cannot
erase the disclosure. Refusals and recovery preserve all evidence and
exclude further progress on the affected journey.

This is a design against e8fb43cb957f479d0afb4bb6c2420f9d88f0fd0b for
[the formal boundary](desktop-image-approval.md#implementation-cuts-and-evidence-still-required).
The next formal increment is one separate self-contained Quint source,
proposed as `specs/desktopimageapproval.qnt`. No adapter, local arbiter,
proof result, host trust or release is supplied here. Keep the reviewed
[records and transport](desktop-image-approval.md), [metadata custody](desktop-image-metadata.md)
and [engine proof](desktop-release-image.md) unchanged.

## What the owner must establish

Model one protected release slot under contention from the start of issue
through permanent closure. The owner serializes compare-and-commit under the
exclusive host, run and release-parent lease. Compare again at commit even
when two callers read the same free slot. The linearization point leaves
exactly the old or the new durable image. Availability, knowledge of the
outcome and delivery are separate. If storage is ambiguous, fence both
possibilities. There is no automatic reconciliation. Require independent
host evidence for this serialization, durable non-rollback across power
loss, permanent global ID exclusion, truthful clocks, authenticated
bidirectional instance and endpoint binding, cancellation barriers and
exclusive control through actual starts and disclosure. A socket peer PID,
a process-local flag or a successful model supplies none of these.

| Independent source | Supplied facts and required cross-check |
| --- | --- |
| External owner | Authenticated operator, launcher instance, fixed entry and imports, approved code, export, pinned policy, lease, roots, epoch, original inspected stage, exact R and hash, issued G and argv hash, authorized principal, child generation, endpoint and channel registration. Compare the entire immutable entry, including operation-specific zero fields, Release, network bits and deadlines. |
| Child and transport | Actual argv, independent owner confirmation, inherited endpoint, running peer, held and named roots, bytes of Open, Call and Reply including echoes, local clock bracket, EOF and errors. Compare both directions, including the owner-supplied pin. Connecting or repeating a correct body gives no rights. |
| Engine and observers | Actual boundary, held input, invocation, execution, measurements, parsed hint, interpreted acceptance, original creation stamps, sets and Result. Compare against separate retained dispatches, receipts and clean issuances. Never reconstruct owner evidence from nested child fields. A child step number proves no observation. |
| Independent verifier and reviewer | Fresh verifier process, same candidate, both submissions, stamps, mounted comparison and detach. Different authenticated reviewer from Produce caller, live decision bound to request, manifest, attempt, asset, final length and digest, destination parent and leaf, decision ID and retained Verify nonce. Recheck throughout Handoff. |
| Launcher and owner after child | Original Handoff input and retained Moved, independently observed wait and streams, actual child and nonce, fresh destination records under held parent and original pins, cleanup, owner reservation and release decision. Child success, stdout, a matching name or a stored reservation cannot supply these. |

Keep the owner's protected evidence outside all mutable input trees. No
live operation without that facility. In particular require a host argument
that a revoke ordered before a start prevents that start. Polling, even
immediately beforehand, leaves a gap. If the start races without a defined
order, classify as possible effect and stop. No guarantee of eventual
delivery or fairness follows from safety.

## Finite machine and observations

Use one ordinary init and step. Start empty, no connection, no approval,
no pending work, no permission, no receipt. Keep small fixed products for
the durable ledger, live session, outstanding message, engine frontier,
external effects, launcher, and audit. Record op (initially `init`), full
typed input, disposition, emitted request or reply, requested next boundary
and actual observations on every row, including refused and unchanged
rows. No trace list in state. Keep history by irreversible slot transitions,
first stop frontier, saturating event counts 0, 1, many and a small
pre-edge audit of the touched slot, pending identity, liveness, permission
and frontier. Count actual writes, starts, deliveries and disclosures even
on an erroneous repeated assignment of identical bytes. Never use the
audit as an enabling condition.

* Two distinct proposals A and B contend for the same protected resource
  with distinct immutable requests and attempts. Two independent peer
  families X and Y can present either proposal. Give each operation its
  own fresh process instance, channel and nonce within a family. Keep
  launcher and child roles distinct. Enumerate all four first winners.
  Allow both proposals to be pending before selection, both commit orders,
  same-attempt rival, same-peer other attempt and crossed contenders.
  Retain the loser as a source of later traffic, including a second request
  for the winning reservation. A rejected independent contender gets a
  refusal without touching the winner. A bad frame on the winning stream
  fences it. Keep this distinction in the event and reply.
* Use finite atoms for absent, each real binding, old generation and
  unrelated values. Assign distinct atoms to the two held inputs, final
  image, invocation IDs, submission IDs, destination, sets and decisions.
  Inputs select actual values, including absent, swapped, stale, equal to
  another slot and fresh alternatives. Draw sender independently of claimed
  child and attempt, presented grant independently of retained grant,
  returned proof independently of submitted bytes, and wait independently
  of terminal. Allow either ordering of the two distinct submission IDs.
  Preserve old nonces across all three operations and attempt replay after
  restart. Include a collision with a pre-existing retired ID at first issue.
* At each event choose its operands from the relevant finite domain.
  Include competing valid and invalid operations even when progress is
  impossible. Independently choose owner availability, authorization,
  local observation, delivery and fault at the edge where each is sampled.
  Do not choose a single scenario or a Boolean saying the guard passed.
  Use typed alternatives for comparisons with the same consequence, such
  as which exact echoed field differs. Partition multiple discrepancies by
  first failing comparison only when disposition, writes and all subsequent
  rights coincide. Preserve simultaneous primary and cleanup errors, hint
  with denial, successful observation with lost reply, stale peer with
  matching bytes and valid owner with wrong local clock. Retain separately
  visible combinations. Require a reviewed partition table before coding.
* Keep exact effect IDs 1–62, including review 47, grants 1/40/48,
  submissions 18/27, move 57, sync 58 and reopen 59. Other engine effects
  share a parameterized pre-current, start, outcome, post-current pattern.
  Represent repeated checks within one boundary by a loop that replaces
  permission and admits loss on every iteration. Include a long-operation
  poll and a separate immediate start check. Do not unroll tool internals
  or import the engine product. The old machine owns their content proof.
* Sequence starts at 1 per channel. Count exactly through validations
  and burn. Thereafter use ordinary interior, last (65536) and exhausted,
  plus a short exact tail as described below. Distinguish expected,
  previous, older, zero, gap, over-limit and stale-channel same number.
  Keep the pending number fixed until resolution.
* Model time by order classes for prior sample, local before, owner now,
  local after, G and R deadlines. Include zero, rollback, epoch change,
  outside either bracket, equality, strictly inside and beyond each limit.
  Permit equal consecutive valid readings. A valid new G may outlive the
  previous operation's deadline within R. No reset of R or extension for
  review. Expiry and revocation can occur without a Call.

At any repeatable current, independently allow a fill input before
sending it. This represents enough successful same-boundary repeats to
leave distance d from 65536 for that send. Choose d from zero through the
longest gap to the next repeatable current or terminal, counting intervening
Calls. Derive and check this small bound from the call graph (current,
dispatch, current and current, accepted, current each need distance two).
Decrement exactly per answered Call once in the tail, never refill, never
wrap. Last permits one Call, then only close if terminal or fail on further
demand. Ordinary interior stays interior. Any concrete first exhaustion
has a last preceding repeatable current at which to select this tail.
Earlier faults remain possible on each ordinary iteration. This is an
overapproximation for unbounded interior loops, not a proof of numerical
capacity. No shortcut crosses a write, pending request or different effect.
Lift bounded witnesses from actual next numbers, expanding fills as real
current exchanges checked individually. Require concrete 65535/65536/65537
and wrap tests. Stop on an unliftable required witness.

## Ordinary transitions and durable cuts

For **each instance** in the table expose proposal with operands, pending
before compare-and-write, atomic commit, committed awaiting confirmation,
and delivery or loss. Keep the pending identity through confirmation.
An owner failure before commit leaves the old ledger. Failure after commit
keeps the new ledger without successful delivery. Permit crash, disconnect,
cancel, revoke, expire, lease loss and ambiguous response at both cuts and
after delivery before use. Also permit clean refusal before commit, an
unavailable store, and confirmed success. Never model an after-write
failure as rollback. Confirmation means owner-to-launcher for internal
writes, and additionally require the checked child Reply where applicable.
Do not invent extra wire opcodes. If implementation splits any atomic
group, reopen the design for its intervening cuts.

| Durable instance | Commit and consequence if confirmation is lost |
| --- | --- |
| Issue P, V, H | Register exact immutable entry with fresh ID, operator decision, operation, intended spawn and lease. No Open from an unconfirmed issue. A committed unused nonce remains excluded. |
| Bind P, V, H | Seal actual authenticated launch instance, channel, roots and argv against that issuance before Open. No rebinding or second Open after loss. |
| Burn P, V, H | Change issued to spent once under full live comparison. Lost positive Reply leaves spent and child unconsumed. |
| Dispatch App, DMG | Persist exact request, attempt, invocation, kind and held measurement once. Outstanding means possible submission even with no ID. |
| Accepted App, DMG | Persist only the matching checked receipt against that dispatch. Preserve it on loss without advancing the engine. |
| Terminal P, V, H | Retain provisional Result including failures, hints, slots, stamps and possible publication. Neither persistence nor Reply makes it a clean issuance. |
| Retain P, V, H | Seal clean Produced, Verified or Moved after exchange, closure and independent child checks. Unconfirmed retention cannot unlock the next stage or finish. |
| Review | Retain distinct authenticated decision after Verified. No Handoff from uncertain review. |
| Reserve | Atomically consume the unique request receipt slot for H nonce, child and exact Moved. Lost confirmation or later failure leaves it taken. |
| Release decision | Permanently mark the reserved right spent before private output. Lost owner acknowledgement withholds output forever. |
| Abandon, revoke, cancel, record outcome or reconciliation evidence | Close unused IDs, record veto or append known evidence to the affected slot. Fence immediately, including before the write. A failed persistence cannot reopen a session. Preserve earlier burns, hints, unresolved effects, reservations and disclosure history. |

Treat stop recording as a bounded final write per affected slot, with
before/after failure leading to fenced observation, never recursive repair.
A restart discards even confirmed live sessions, pending success, permissions
and unspent delivery capability. Preserve the exact ledger including
unconfirmed writes, close old epochs, deny reuse by either peer or attempt.
If abandonment was never committed, the old epoch itself excludes use.
No restart reconstructs permission from a record. Distinguish child link
loss from owner loss and a supervised clean half-close from either. Allow
late requests, responses, repeated restart, observation and bounded
containment after stop or release. Never use an absorbing state that
prevents testing a second request.

### Ordered exchange

1. Require the independently authorized inspected input for Produce,
   clean retained Produced for Verify, and clean retained Verified and live
   review for Handoff. Recheck authorization at issue, bind, Open, service,
   delivery, use, retention and finish. Compare actual peer independently
   of self-identification. Permit Open exactly once on the bound channel.
2. Separate send, service and matching delivery. One pending Call from
   send through Reply, including while a write is pending. Match magic,
   direction, opcode plus 128, child, channel, nonce, sequence, effect,
   full G, result, errors and sampled time. Reject an unsolicited, double,
   mismatched or late Reply, second Call, wrong body, sequence or scope.
   A negative status, malformed Complete, broken stream or uncertain
   delivery terminates forward rights. Record the actual reply separately
   from whether the recipient accepted it.
3. Before opcode 5 require respectively no validation, 2, or 2 then 3
   then 4, each against owner evidence with its own positive Reply.
   Burn only at the corresponding Grant. Permit early negative terminal
   without successful admission. No successful terminal at this point.
4. Opcode 6 requires confirmed consumption. A matched fresh response
   can arm only its exact boundary and purpose. Grant has a post-check,
   no pre-consumption current. At other effects request pre-current,
   then a distinct forward action with actual actor, effect, object,
   network scope and live observations. Atomically test current scope
   and spend it at start. Carry an in-flight marker until observation,
   recheck and post-current before advancing. A post-check cannot pay
   for the next start. Extra in-boundary checks replace permission.
   Acks, validation, polling, cleanup and a repeated check do not count
   as the action. Explicitly offer start without permission, duplicate,
   wrong purpose, skipped and regressed effects. Invalidations clear
   authority even between positive delivery and use. Internal reads,
   source lease checks, waits and launches must refine this same rule.
5. For each submission split engine intent, opcode 7, durable dispatch,
   Reply, renewed current, spawn, execution observation, interpretation,
   opcode 8, retained acceptance, Reply, engine interpretation, current
   and measurement. Only bound clean Not_Started establishes no start.
   Allow started failure, unknown, malformed, denied, timeout and missing
   or parsed ID independently of success. Preserve diagnostics without
   upgrading them. Require distinct invocations, IDs and digests for
   archived App zip and signed DMG, neither input the final image.
   App must precede DMG. No retry even on Not_Started. Recheck acceptance
   against actual execution and held bytes. Preserve uncertainty after
   critical effects and independent cleanup failure as in engine_stop.
6. At 57 separate absent or occupied destination, authorized move start,
   exclusive rename taking effect, observation or loss, then separate
   parent sync and durable reopen at 58/59 with their own start, physical
   completion and confirmation cuts. Allow actual prior or new physical
   image under unknown observations. Never modify an occupied name.
   A possible move followed by loss requires recovery. Apply the same
   before/after distinction to candidate close and any physical evidence
   write represented by an engine boundary. Preserve unresolved mounts.
7. Opcode 9 can propose clean completion only at 39, 46 or 59 with the
   exact issuance and publication, no primary or cleanup error. Require
   Reply then orderly half-close and exact EOF both ways. Model independent
   output, stream close, wait, identity, reap, descendants and cleanup
   vetoes before retention. An early negative may report evidence only.
   Handoff child completion means moved pending launcher. Never issue a
   child Receipt.
8. Launcher uses the live owner session after normal child close. Validate
   Moved, then bracket waited (60), fresh four-file reinspection (61)
   and reserve_receipt (62) with separate launcher current checks.
   Reservation precedes final current. Require actual engine_finish
   Complete, Received, exact Receipt and successful remaining cleanup.
   Require confirmed owner release decision and one separate still-live
   private disclosure action. Consume its one-shot right at exposure,
   including possible exposure on uncertain output. Distinguish withheld,
   exposed and delivery unknown. Lost recipient confirmation after exposure
   permits no repeat. No public output of receipt, installation or remedy.

### Independent safety audit

Define safe as a conjunction over observations and the entering facts,
independently of dispatch, fixture constructors and mutation switches.
Require exact durable deltas and framing of every untouched slot, including
on denial. Check winner immutability, uniqueness by nonce and request,
monotone stages, ordering of observed milestones and actual last effect
against completed count. Check pending cardinality and exact correlation,
advance only on confirmation, no partial success on refusal. Check each
positive decision and each **actual start** against the pre-edge credential,
epoch, authorization, clocks, spent grant, purpose and unused permission.
Check permission disappears on use and invalidation. Check both directions
of dispatch/start/receipt accounting against actual event counts and
retained bindings. Require the precise predecessor chain through wait,
reinspection, reservation, final current, finish and acknowledgement for
each exposure. Preserve first stop, uncertainty and counts across later
traffic. A stop before exposure implies zero disclosures forever. A later
stop preserves prior exposure. Include a totality audit for valid progress
and expected negative dispositions so refusing everything fails too.
Use explicit previous fields or independently computed frame comparisons
from old and proposed new values before writing. Never set an audit bit
from the branch name, success flag or the guard it checks.

## Executable obligations for the next increment

Freeze a manifest of ordinary directed declarations and expected row counts
before running. Use unique lowercase names
`iap_<family>_<operation>_<site>_<case>_<ordinal>_run` with distinct
case-sensitive and case-folded stems. Never reuse a name for a helper,
value, action, property or file. Require one ITF per declaration and a
bijection from obligations to named assertions. Expand matrix entries to
concrete tests. Each starts at init, calls ordinary transitions, asserts
the immediate changed and unchanged observations and safe, then probes
the next request and checks its actual disposition. No fabricated state,
conditional assertion on an unreachable antecedent or test-only action.
Use deterministic prefixes with explicit operands and no zero repetitions.

* Complete all four winner combinations through disclosure. Include both
  orders of competing proposals, either submission ID order, repeated
  current, equal clock samples and valid Verify after old G expiry.
  Check three distinct burns, two dispatches, starts and acceptances,
  one move, one reservation, one release decision and one disclosure.
  Follow success with repeat release, reserve, restart and crossed issue.
* For **every table instance**, reach pending and committed independently,
  fail owner on each side, inspect exact ledger and absent confirmation,
  restart, replay the original and a crossed command. Also lose the
  acknowledgement on a surviving owner, and disconnect immediately after
  delivery. Include every negative terminal and abandonment path. At
  physical cuts check both actual images separately from observer knowledge.
  At burn check spent with zero child authority after Reply loss. At
  dispatch check possible submission with no ID and no second spawn.
  At reserve check taken even after failed final current. At decision
  check spent with zero output on loss, then separately lose delivery
  after output and require count one.
* Exercise each invalidation independently before service, after commit,
  after Reply before use, during work, after observation before post-check,
  during wait, before and after reserve and immediately before disclosure.
  Include blocked cancellation, review replacement, denied optional network,
  deadline equality for each limit, bracket failure and epoch rollback.
  Require zero **new** starts after the cut. Test known failure, unknown
  outcome, cleanup uncertainty, containment, late success and restart.
* For each opcode exercise missing prerequisite, duplicate, stale echo,
  wrong effect and negative response where applicable. Include double
  Open, concurrent send, wrong sender with exact claims, wrong attempt
  with correct sender, old channel at sequence one, old Reply during a
  new current, terminal as last legal call and exhausted before terminal.
  Vary each evidence comparison alone, including absent owner record
  with internally consistent child chain. Exercise each downstream veto
  with an otherwise clean predecessor. Require a positive sibling for
  every refusal guard. Check the exact last permitted frontier, reply,
  pending slot, errors, uncertainty, next demand and receipt absence.
* Keep command negatives separately executable in native tests. Malformed
  argv wins Usage 2 before environment, descriptors or output. Valid dry
  presence including empty denies even help with exit 1 and zero authority
  reads. Clean help needs Help_Written. Read_Authority alone never implies
  success. Cross each verb with all completions and primary, cleanup and
  output failures. Require exit 0 only for its clean matching completion.
  Check negative terminal, wrong publication, missing or duplicate stdout,
  partial output, extra bytes, EPIPE, stderr, wait and close faults. A
  child zero exit cannot override launcher failure.

### Guard-removal controls

Each name below is a distinct mutant step, from ordinary init with the
same choices and unchanged safe. Remove only the indicated comparison at
the decision that can actually change the observable. Offer the probe in
ordinary step too. The ordinary twin must refuse or fence at that exact
edge. Require the first bad event below, with every other prerequisite
satisfied. A later generic failure earns no credit.

| Mutant steps | First distinguishing event, respectively |
| --- | --- |
| rivalIssue, reuseNonce, skipBind, trustClaim, crossAttempt | second winning commit from stale free read, retired nonce issued, Open without binding, foreign actual endpoint with matching claim, other attempt admitted |
| secondOpen, pipelineCall, skipSequence, staleReply, wrongEcho | repeated Open, second pending send, gap serviced, previous current Reply accepted, wrong echoed G accepted |
| skipProduced, skipVerified, skipApproval, selfReview, staleReview | consume without required validation 2, 3 or 4 respectively, producer approves, replaced decision accepted |
| doubleBurn, inferBurnAck, reviveAbandoned, reviveRestart | second spend, permission from spent but undelivered burn, closed ID reused, pre-crash authority used |
| skipCurrent, reuseCurrent, crossEffect, ackAsStart, skipPost | forward start before current, second spend of permission, start for different boundary, dispatch acknowledgement counted as start, progress without post-check |
| ignoreAuthority, ignoreNetwork, ignoreRevoke, ignoreCancel, ignoreExpiry, ignoreOverall, ignoreClock, ignoreLease, ignoreDisconnect | positive decision or start despite respectively withdrawn authorization, absent bit, revoked decision, cancellation, G equality, issuance with proposed G deadline beyond R, regressed sample, lost lease, broken connection |
| duplicateDispatch, spawnBeforeAck, staleSpawn, repeatSpawn, hintAccepted, swapInput, reuseSubmission, lostAcceptance | second dispatch, spawn before confirmation, spawn without renewed check, second start, diagnostic promoted, wrong held bytes accepted, App ID reused for DMG, advancement on lost opcode 8 Reply |
| moveOccupied, retryMove, skipSync, trustTerminal, skipEof, trustExit, skipReap, skipDescendants, skipReinspect | occupied move, move after uncertainty, reopen progress without sync, provisional issuance promoted, promotion on trailing data, wrong waited child accepted, missing reap accepted, survivor accepted, stale destination accepted |
| duplicateReserve, undoReserve, foreignReserve, skipFinalCurrent, skipFinish, skipCleanup, releaseBeforeAck, releaseUncertain, repeatRelease | second reservation, reservation cleared after loss, wrong Moved reserved, finish after failed final current, release without Received, cleanup veto ignored, disclosure before decision confirmation, release after ambiguous prefix, second exposure after lost delivery |
| trustChild, ignoreNegative, wrapCall, reviveLostWrite | matching child record accepted without owner record, negative Reply advances, Call after 65536, committed unconfirmed issuance reused |
| acceptWithoutDispatch, repeatAccepted, skipMeasurement, trustNotStarted | unmatched acceptance retained, duplicate acceptance retained, advancement after failed remeasurement, unbound Not_Started clears uncertainty |
| ignoreOutput, skipMoved, skipReserve, repeatDecision | clean retention after output failure, launcher accepts substituted Moved, release decision on free slot, second release decision on spent slot |

For ignoreOverall target the issuance constraint while now is inside
both deadlines. Once G is bounded by R, now at R also fails G. Keep
that ordinary double-failure case without claiming it isolates R.
For ackAsStart remove the purpose check on an attempted use of the
dispatch ack as a start token. For releaseUncertain probe the owner
decision while the outcome is unresolved, before any release right
exists. For repeatRelease challenge the spent output right with the
same otherwise valid delivery demand, including immediately after
a confirmed disclosure before teardown.

Avoid redundant guards that make these controls dead. For example, test
absence of an individual validation at the first positive authorization
that depends on it, allowing an attempted consume with a missing slot.
Keep invalidation as a separate event. Test a delayed already prepared
start at the cancellation barrier where the live test is decisive, before
discarding the pending work. When a veto clears all authority atomically,
mutate the veto at that transition and require the immediate erroneous
retention of a usable right as the violation, then demonstrate its use
on a directed continuation. Do not require a cleared token to remain
present for a later probe. If an independent check still prevents a
difference, stop and review the control and invariant. Never disable two
guards, change the initial state, manufacture a bad audit value or count
an unrelated violation. Require native mutation twins at the corresponding
production decision and rejection of corrupted replay observations.

## Size, compiler and verdict discipline

Budget roughly 58 non-grant/non-review effects at seven transitions each
(two three-edge currents and an action with observation), plus split
separate observations, physical outcomes, grants, validation, owner
writes and closure. Plan for
about 550–700 clean transitions. Budget 1024 steps for each bounded
witness including late probes. Count actual longest directed prefixes
before submission and increase the simulation budget on review if needed.
No such bound on exhaustive safety. Four winners times two ID orders
times about 700 positions gives about 5,600 ordinary clean positions
before sequence tails. With four tail alternatives and roughly 20 local
probes this suggests about half a million distinct event rows before
stopped continuations. Even eight distinguishable late probes per fault
can push this into millions. These are planning estimates, no verdict or
runtime prediction. Measure reachable states and transitions separately
where available.

Use event-local choices and shared prefix helpers. Store independent
inputs on their event and only carry facts needed for later comparison.
Do not multiply the entire ledger by unused future fault vectors. Share
identical fenced continuations only where durable facts, physical outcomes,
first stop and replies agree. Keep every competing choice available.
Bias Rust toward clean prefixes using nested small finite draws with
rare general faults and frequent site-specific probes at their exact
opportunities. Aim for aggregate early-stop probability below 1/1000 per
ordinary step on the long path. Include all probes in all relations with
identical ordinary sampling support. For reliable deep refutations add
a common optional bias parameter to the sampler only, independent of
guard selection. At the named opportunity give the corresponding actual
probe extra weight (including its setup if multi-edge). Apply the same
bias to the ordinary twin. Preserve every ordinary alternative, input,
order and successor. Review the unbiased and biased supports for equality.
No mutation parameter reaches input construction or the audit. Avoid
hundreds of identical expanded Veil branches.
Count choices including nested alternatives and inspect actual seed
coverage. A missed deep control stays open.

For a concrete prefix recipe take A with Y, let X propose B before
commit, reject X at commit and keep Y. For each grant send the listed
validations in order, consume, then current. For each ordinary effect
send current, deliver a positive Reply after service, start and observe
cleanly, then complete another current exchange. At 18 and 27 insert
dispatch and renewed current before spawn and acceptance after execution.
Close each operation with terminal, both EOFs, clean wait and retention.
Insert review between V and H and use the launcher path at 60–62.
A burn-loss test truncates this recipe at the first opcode 5 commit,
drops the Reply and presents the identical Call followed by current.
A dispatch-loss test truncates at opcode 7 commit and attempts spawn.
A cancellation test delivers the renewed current then revokes before
spawn. A reserve-loss test drops confirmation at 62 and repeats reserve.
A disclosure test loses downstream confirmation only after the actual
output and asks again. Each prefix must be constructible with literals
or fixed independent fixture vectors, without consulting requested next
action or the transition's success predicate for the expected result.

Follow [source encoding](veil-source-encoding.md),
[compilation limits](veil-compilation-limits.md) and
[pre-state binding](desktop-image-prestate.md). Use small named records,
closed scalar domains, total first-order helpers and finite nonempty
explicit oneOf choices. Avoid wide derived products, long spread chains,
recursive generators, partial indexing, maps of histories, implicit
defaults, higher-order action dispatch and random draws inside pure
helpers. Use Rust-supported concrete then/expect prefixes and positive
bounded reps as in desktopimage. Keep choice and parameter names fresh
across expanded actions, no shadowing of mutable variables, fields in
scope, imports, builtins or generated raven_ names. Use distinct names
for actual arguments, old projections, proposed values and next demand.
No reads of uninitialized variables. Bind every RHS before a single
simultaneous assignment with one bare local per variable. No interdependent
writes through definitions. Inspect lowering for old versus new aliases
using mirrored distinct peers, previous versus next sequence, pre-burn
versus spent and reservation versus release. Compare raw successors with
Rust and hand-derived rows. Reject unsupported Rust forms, ambiguous
binding, lost guards, disabled refusals or changed choice order.

Require standard compiled Veil with separate unique resolved raven_inv1
and raven_defined selectors, correct init, ordered step expansion,
mutable fields, property bodies and definedness including unsuccessful
choices. No extra assumptions, constraints, depth cutoff or backend
override. Stop on missing ordering instances, proxy, simp, grind,
abstraction or doesNotThrow failures, even with a displayed count.
No private checker, converted traces, hand-selected smaller model,
pin change or shared installation repair. If estimates prove excessive,
return for review with the specific failed stage. Preserve obligations
and prove any later encoding equivalence before changing the source.

## Coordinator acceptance and subsequent replay

Only the coordinator executes these future obligations. First review the
model, the concrete input partitions, cut inventory, witness lengths and
control-to-guard mapping. Check `raven veil install --check` readiness.
Use `python3 -B scripts/migration/formal.py` with each following argument
sequence separately. M denotes the proposed file, D and S distinct private
directories under .raven, T exactly one named mutant step above.

1. `raven quint check M`
2. `quint test M --backend rust --match '_run$' --seed 12345 --out-itf 'D/{test}.itf.json'`
3. `quint run M --backend rust --invariant safe --seed 12345 --max-samples 1000 --max-steps 1024 --n-traces 1000 --out-itf 'S/{seq}.itf.json'`
4. `raven quint verify M --invariant safe` on ordinary step. Require exit
   zero, error-free ok, no violation, positive explored count, exhaustive
   default termination and exactly holds safe with Veil.
5. `raven quint refute M safe --step T --seed 42 --sim-samples 20000 --sim-steps 1024`
   separately for every T. The positional property is safe. T selects
   the faulty relation, never the predicate. Require Rust first, exit
   zero and exactly violated safe with the intended reachable counterexample.
   Inspect the complete prefix, first differing input and failed conjunct.
   Verify the same prefix against ordinary guards. Exit 1 is the opposite
   verdict, 2 usage, 3 no verdict. Neither a failed test, a violation of
   ordinary safe, undefinedness, nor any nonzero exit kills a mutant.
   Missing witness or inability to distinguish the selected step leaves
   that obligation open. Do not use the default 60-step refutation depth.

Require actual directed assertions, nonempty exact inventories, both
successful journeys and all negatives. Retain source and import hashes,
options, bounds, seeds, tool versions, Raven commit, engine, state counts,
trace paths and digests, final statuses and complete stdout and stderr log
paths. Reuse intact identical passes only. Consult normal search history.
Two heavy jobs globally, long jobs last, 180 seconds per search unless a
longer limit was justified and recorded first. No identical timeout retry.
One isolated retry for a system kill. Only after native no verdict may
one named model use Java with recorded reason and immediate teardown.
Missing readiness, compiler or evidence, timeout, partial log, conflicting
verdict, unexpected witness or teardown failure keeps the gate open.
No dependent stateful Odin work until independent review and the formal
gate succeed. No new exact algorithm. Require a reviewed Lean theorem
and proof first if one becomes necessary.

### Separate current-consumer gate

Plan a distinct typed ITF driver under tests/desktop_image for this
source, leaving [engine replay](../../tests/desktop_image/replay/README.md)
alone. Freeze a field-to-type and operation-to-callback inventory with
the model. Require complete strict decoding of init and every row,
canonical integers, fixed record membership, enums, ranges, consecutive
indices, no duplicate keys, missing or extra fields, traces or rows.
Obtain names, lengths and digests from an independently reviewed inventory.
Drive only op and decoded external operands. Supply immutable independent
fixture records by atom, real transport observations, fault positions
and controlled scheduling barriers. Never copy expected state, audit,
reply, next action or success into an input. Derive actual counts from
observed calls, durable deltas, waits and outputs. Compare every field
including refusal, pre-edge audit, requested action and post-stop stutter
from initialization. Reject unsupported cases. Check decoder corruption,
swapped slots, omitted events, truncated prefixes and wrong output as
negative controls. Preserve original and minimized reproducible failures
with seed, row and differing field.

| Later production consumer | What replay must actually exercise |
| --- | --- |
| desktopimage/command.odin, command_authority.odin and private command host | parse_image_command, decide_image_command, validate_image_command_authority and image_command_exit_status with real observed results. Keep public output and malformed IO tests separate. |
| desktopimage/native/approval_wire_darwin.odin, approval_records_darwin.odin and approval_channel_darwin.odin | Exact records and session decisions in both roles, Open and pending correlation, Engine_Effects.validate_produced, validate_verified, validate_approval, consume, current and execute, and terminal exchange. Exercise owner-facing comparison and handling of both write outcomes through the actual adapter. |
| native/engine_produce.odin, engine_verify.odin, engine_handoff.odin, engine_state.odin and engine_tools.odin | engine_produce, engine_verify, engine_handoff and their actual boundary callbacks, engine_current, engine_complete, engine_stop and interpret_tool_result via the engine. Compare local dispatch intent separately from durable dispatch and observed spawn. Preserve engine checks after adapter interpretation. |
| native/launcher_finish_darwin.odin and private launcher bridge | Actual engine_finish with Engine_Launcher.validate_moved, current, waited, reinspect and reserve_receipt, engine_reinspect_records via finish, then actual cleanup, owner confirmation and single private output decision. |
| cmd/noko-desktop-image/release_launcher.py and tests/desktop_image/approval.py | Separate paired foreground host tests for real lease, descriptors, independent wait, drains, stream failures, cancellation and descendants. A recording external owner supplies controlled facts only in tests. Its assertions cannot establish host durability or replace replay of production decisions. |

Use the reviewed paths under odin for production files. Require the
actual session transition used by callbacks to be callable by the driver.
A duplicate reducer, a scripted successful owner or direct use of private
engine internals cannot close replay. If decisions live outside the Odin
consumer require paired observations of that component or keep the
corresponding comparison open. Keep synthetic wire tests and fixture
journeys isolated from Release. No new production fixture entry. Keep
the session owner alive through callbacks and joins, copy retained borrows,
check allocation, close and cleanup failures, preserve one allocator and
one release, and keep dependency direction and all safety checks.

Retain [desktopimage.qnt](../../specs/desktopimage.qnt) unchanged with
orderedPrefix, nestedEvidence, handoffEvidence, all 107 directed traces,
1,000 seeded traces at 80 steps, retained 84,620 combined rows, exhaustive
safety, outerFirst, skipAppTicket, reuseAppAcceptance, hashBeforeStaple,
acceptForeignManifest and publishAfterFailure refutations and separate
current replay. Preserve all existing bounds, proofs, mutation controls,
dependency checks before and after, package and importer tests, safety,
sanitizers, check modes, dry goldens, A/B command journeys, source and
mode checks, metadata, custody, fault matrices, independent offline reader
and final integration suite. Review the exact checked revision. No gate
has run for this design. Host evidence, implementation, verification,
replay and release acceptance remain open.
