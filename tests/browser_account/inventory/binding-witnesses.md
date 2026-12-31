# B binding witness inventory

The [B section of adversarial.json](adversarial.json) is review data for the future
`ceremony.json`. The [remaining design](../proofs/binding/remaining.md) was reviewed
at `113fba8da8248c3c766fede6f257483d5799243d`. The normative inputs are
[Immutable witnesses and controls](../../../docs/migration/browser-ceremony-models.md#immutable-witnesses-and-controls)
and [the session contract](../../../docs/migration/browser-account-session.md#b-complete-the-browser-ceremony),
including its [publication protocol](../../../docs/migration/browser-account-session.md#publication-boundary-required-by-b-and-extended-by-c)
and [ledger](../../../docs/migration/browser-account-session.md#source-manifests-and-verification-ledger).
The standalone [binding model](../../../odin/webauth/account_binding.qnt) is byte
identical to the source identified in the receipts at `67743bcff`. This review
concerns model paths. Installed and native correspondence remain open.

## Reading the literal vectors

- A stable case reference is the model key and exact run name or mutation X.
  Within B, `vectors[run][row-1]` identifies the edge for row ≥ 1. The
  `<run>:<row>` edge key names its first occurrence in this inventory. Row 0
  is always `initRow`. Each edge's old state is the previous row's complete
  `s`, including at a reused edge. Each disabled prefix uses the same edge keys.
- Build the literal comparison valuation by applying the dotted leaf replacements
  in `input` to `initRow.inp`, those in `state` to the previous `s`, and
  those in `observed` to `initRow.observed`. Each leaf replaces the previous
  value in full. Set literals are complete arrays, compared by membership,
  including the empty array. The new result and effect are explicit every row.
  A lease, slot or subject present as context in `chosen` is a literal typed
  value. Those choices preserve otherwise masked operands, including login
  options clock/store arguments, registration verification's asserted argument
  and login commits' invitation clock argument.
- `arm`, `branch`, `chosen` and `guards` describe a production witness
  for each ordinary edge. On a mutant's terminal edge they describe the
  corresponding **control** choice and old guards. Only the named decision
  changes on that edge. `oldTests` records relevant wrapper operands and
  `priorInviteAge` is present when the shared invitation guard samples.
  An enabled refusal still writes the complete valuation.
- The proposed comparison order is depth-first in the source declarations
  at lines 6–36 and 77–81, with each set compared as one field. There is no
  independently reviewed B comparator order in the supplied sources. The JSON
  lists all differing fields under the proposed order so the later models
  inventory can reconcile the order before freezing the manifest. The ITF
  serialization order (`effect, inp, observed, result, s`) differs. For
  example it would put `effect` first for equalDeadline, where the proposed
  order gives `s.committed`. It would also hide that the first difference
  for wrapSlot in declaration order is `s.work.phase`, ahead of
  `s.highWater` and the zero identity.
- Expected names, inputs and posts were transcribed from the approved positional
  table and the model definitions and helper bodies. Trace references and
  receipt fields under observations describe historical inputs separately.
  There are no raw traces or engine state dumps here.

## Production choices and definedness

The table exhausts the 40 syntactic production `oneOf` sites. A witness in
parentheses applies only when its enclosing branch is enabled. A chooser
witness proves membership, including for masked operands. For every row use
the stated old-state guard and the common invitation test described below.
`checks` in the table are source conditions.

| Source branch | Chooser domains and one member per site | Old-state checks and projections |
| --- | --- | --- |
| optionsStep (654–660) | ids (A), kinds (login), times (before), locks (acquired) | Either arm. Request is generation 1, current ticket, slot 0 at old incarnation. Login masks the clock and store. Register samples only with the store and current owner. |
| takeStep (662–670) | ids (A), kinds (login), times (equal), five lease expressions (noLease) | Running and idle work. Other lease members are request and secondRequest at old incarnation, request at the other incarnation, and current incarnation with retired ticket. Every constructor is a total record update. If members coincide, noLease remains a member. Absent pending still projects noCeremony. |
| verificationStep (672–677) | challengeA/challengeB/missing (challengeA), rawFinish (verified), counters (0) | Running and taken work. Route, kind and lease come from work. Only login keeps the selected counter. |
| commitStep (679–696) | commitCuts (before/before/acquired/acquired), then in the registration override empty/last/full (last) | Running and checked or committed on both alternatives. The override also requires checked register work, constructs the fixed good cut and updates population. The outer sample still has a witness in the override. |
| reservationStep (698–701) | hashes (hashA) | Running and committed work. Success requires current owner, empty slot and water below 2. Retired debt, full and exhausted are enabled refusals. |
| insertionStep (703–729) | populations (room), clock_failure/ttl_overflow (ttl_overflow), busy/uncertain at store (busy), database (busy), host (uncertain), failed/uncertain (uncertain) | Running and reserved work, including the fixed combined full/ttl_overflow/acquired/busy/uncertain/failed cut. Old work supplies hash, kind and allocated lease even on refusals. |
| deliveryStep (731–748) | deliveries (complete), leaseChanges minus exact (slot), times minus before (equal), busy/uncertain host (busy) | Running and nonempty slot. Carry old lease except in the stale alternative. Stale variants independently change slot (2→1, otherwise 2), generation (2→1, otherwise 2), ticket (retired), incarnation (2→1, otherwise 2), or use noLease. For time/host/stale families, fault is complete. |
| cookieStep (750–772) | hashes union none (none), times minus before (equal), busy/uncertain store (busy), busy/uncertain host (busy) | Running. The hash chooser also applies to an empty slot. The other three families require live and use its hash. |
| eligibilityStep (774–794) | leaseChanges (exact), times minus before (equal), busy/uncertain store (busy), busy/uncertain host (busy) | Running and nonempty. Read old slot hash and lease. A provisionally held or retired slot can enter the action and receive stale_binding. |
| logoutStep (796–800) | hashes union none (none), locks (acquired) | Running. No slot guard. Use the selected hash to retire or observe absence/debt. |
| deletionStep (802–806) | hashes (hashA), deletions (confirmed) | Either arm, with hash membership at the wrapper. Deletion of an owned nonretired row returns retirement_required before any removal. |
| ownerStep (808–812) | replaceOwner/observeOwner (replaceOwner), pinClasses (replaced) | Direct in stopped arm, reached through externalStep in running arm. Observe uses acquired host; replace has no host lock. |
| externalStep (814–825) | subjectChanges (key_bytes), inviteChanges (exact); nested ownerStep reuses the preceding two sites | Running. Subject changes are based on stored, and key_bytes selects K when stored bytes are L, otherwise L. Revoke requires registered. Invite changes preserve invitation age. |

At commit, the exact 13 source choices in
`ceremonyTime/inviteTime/storeLock/hostLock` order are:

```text
before/before/acquired/acquired
equal/before/acquired/acquired
after/before/acquired/acquired
clock_failure/before/acquired/acquired
before/equal/acquired/acquired
before/after/acquired/acquired
before/clock_failure/acquired/acquired
equal/equal/acquired/acquired
before/before/busy/acquired
before/before/uncertain/acquired
before/before/acquired/busy
before/before/acquired/uncertain
equal/equal/busy/uncertain
```

The registration alternatives use populations empty, last and full with the
fixed before/before/acquired/acquired cut. The main cut gives register room
and login none. Commit precedence is duplicate, work phase, store, host,
authority, clock, ceremony deadline, invitation deadline, invitation facts
and spent state, credential, capacity, key, counter, then the write. The
counter condition groups `(prior mismatch or disallowed asserted)` before
its mutation exception. Insert checks time before store, DB and host, then
authority, key, capacity, occupied hash and explicit failure. Preserve the
fixed combined fault and both prior and device row loads in production.
They are part of the source choice inventory even though the directed vectors
use only prior row and individual insertion faults.

For prior and device loads, started must be empty and rowB absent. Restart
requires incarnation 1 in both arms. IdleCut is unconditional in both arms.
Every literal collection is finite, including records in commitCuts. The
exclusions above use set difference, with equal and slot respectively
surviving, and the two hash unions add none. IdentityOf, pending,
challengeFor, route selection and rowAt have total branches. In particular
rowAt on none returns absent even when slotFacts is bound before a refusal.
putRow is used with a chosen hash, work's reserved hash, or a held slot hash
on its write paths. The cold records have all projected fields. Updates
preserve all other fields. The only increments here are redemption and
high-water allocation. Production registration reaches the increment from
zero redemptions, and allocation reaches it from `0 ≤ highWater < 2` under
the reviewed I. Comparisons and projections need no division, indexing or
partial lookup. These observations concern source expression definedness.
Quint engine handling of pre-bound expressions, disabled alternatives and
action evaluation remains a separate obligation.

## Common post and reviewed translation

At lines 83–89 the five literal init assignments admit the valuation in
`initRow`, yielding the zero-step reachable witness in the translated
relation. At lines 519–539 `p` is old `s`, `cut` is the new input, and the
decision and post are pre-bound before the age test and all five writes.
The shared test admits the edge when sampling is off, or the sample is
clock_failure, old age is before, sample equals old age, or sample is after.
Sampling requires non-none invitation time, acquired store, options or acquired
host, and current owner. Clock failure can pass the test without advancing
age. Register equality and after advance age even when that decision refuses.
Login masks inviteTime. On idle, inviteTime, host and store are none, so from
any old valuation choose idle in the stopped or running arm. The post is
old state, init input with op idle, result idle, effect none and noEvidence
with old stopped. It rewrites the observables. This exhibits a step without
requiring progress beyond idle.

Pin handling precedes generic checked owner loss, followed by normal dispatch.
Where observation occurs, the final owner is rawClass for observeOwner and
old owner for other cuts. Otherwise it is the decision's original owner
fact. The final stopped fact always comes from old state. Commit evidence
takes consumed status, prior commits/redemptions, snapshot, live subject
and asserted counter before the write. Session evidence uses the old slot,
hash row, highWater and old subject. The changedOwner busy-host refusal and
the oldRow/fullDatabase store refusals exercise paths where host/owner facts
must not be inferred from the final state. Every enabled source edge shares
one post and writes each of `s, inp, result, effect, observed` once. Disabled
wrapper tests may coexist with well-formed pre-bound expressions.

The reviewed [Common](../proofs/binding/Common.lean) uses the same five
write post and the same invitation test. The [Ceremony](../proofs/binding/Ceremony.lean),
[Commit](../proofs/binding/Commit.lean), [Insert](../proofs/binding/Insert.lean),
[Session](../proofs/binding/Session.lean) and [Lifecycle](../proofs/binding/Lifecycle.lean)
lanes consume the generated memberships, tests and writes at the cuts above.
[Join](../proofs/binding/Join.lean) splits the two tested arms in their
5/16 source order. The 18 safe conjuncts in evaluation order are repeatCeremonySafe,
doubleRedeemSafe, equalDeadlineSafe, equalInvitationSafe, changedSubjectSafe,
staleCountSafe, cookieReentrySafe, registerLoginSafe, reuseSlotSafe, wrapSlotSafe,
evictLiveSafe, reviveLogoutSafe, committedAfterTake, ownedRows,
deliveryBeforeActivation, authorityLossSafe, the combined 0–2 water bound,
and no live or provisional slot while stopped.

Direct inspection of the [translator](../proofs/binding/translate.py)
shows old-state scope for step, full-valuation scope for safe, right-nested
action alternatives, membership under choice, explicit set exclusion and
record-field update. The local packet provides the reviewed mapping and
proof records, including the frozen tree and term digests in
[preservation](../proofs/binding/preservation.md). The frozen tree and
emitted AccountBinding.lean bytes were unavailable here. A fresh byte-level
source-to-tree-to-term review remains open. Keep the 14 pre-repair controls
and the separate post-repair pinned-tree rerun with their original scope.
The directed and guide suffix is outside the translated closure.

## Directed path audit

Rows below are zero-based and include init at 0. Each listed cut refers to
the expanded typed operands, old state and expected post in the JSON vector.

| Run stem | Guards and observations walked |
| --- | --- |
| enrollOnce | A starts from cold, is taken from idle and verified before the one redemption at 4. Empty slot reserve, absent row insert, then exact provisional delivery. |
| twoOptions | A and B start unspent with distinct challenges. B takes first while A remains pending, commits at 5, inserts and aborts clean. Revocation clears registration at 9 with redemption held. A then takes and verifies, and its commit at 12 is refused solely on the spent invitation facts. The opposite A-then-B order is the doubleRedeem pair. |
| repeatedTake | A equality at 2 consumes before returning expired. A fresh idle take at 3 sees no pending ceremony. |
| wrongKind | Register pending, login take consumes A before wrong_kind, subsequent register take sees missing. |
| expiredTake | After at 2 consumes A with idle work and no commit. |
| equalCommit | Verified A equality refuses at 4. B reaches reserved, the TTL cut at 10 wins before locks and leaves no row. Restart preserves water and advances incarnation. A2 reserves, unobserved missing pins at 17 then checked insertion latches loss at 18. |
| expiredInvite | Register A remains checked until the before/after sampled commit at 4. Age advances and work clears with no redemption. |
| changedOwner | Replacement at 4 latches only at the checked commit at 5. Stopped replacement, options, observe and idle take their own stopped arms through 9. Restart at 10 recovers. With new A checked and B pending, replacement followed by busy host at 16 clears A work without latching; restoring at 17 permits B take at 18. |
| changedKey | A snapshot K vs live L refuses commit at 5. B verifies L, commits L as stored bytes, reserves, then sampling again flips live bytes to K. Insert at 12 refuses against the L snapshot. |
| zeroCounter | Zero asserted against zero succeeds; old live counter and post counter remain zero. |
| risingCounter | Sample one before options, verify assertion two, then commit two with matching pre-write snapshot/live counters of one. |
| staleCounter | Verify zero then sample one, refusing commit at 5 with sampled counter retained and no write. |
| issueLogin | Provisional slot rejects eligibility at 7, pending at 8 leaves it provisional, complete at 9 permits eligibility at 10. B commits then hits live capacity at 15. Unobserved replace, busy logout, then acquired status at 18 retires A and leaves its row owned. |
| registerOnly | Registration delivers, mapped status is advisory at 8 and matching eligibility at 9 gives lifecycle_only. |
| oldRow | Prior load from cold, signed-out status, A insert to hashB hits conflict at 8. B uses hashA and store uncertainty at 14 refuses without checking owner; prior hashB survives. |
| fullDatabase | Prior hashB survives capacity refusal at 7 and store busy at 13. No insertion or ownership claim for hashA. |
| exhaustedSlot | Both increasing slot identities have been issued, retired and deleted; restart retains water 2. The third committed work refuses reservation at 24. |
| physicalReuse | A retires and deletes first; B allocates ID 2 at the same modeled slot. Matching connection with ID 1 is stale at 17; exact ID 2 succeeds at 18. |
| deleteConfirmed | A retirement and deletion precede signed-out status. B's provisional lease is unchanged by busy host at 17, then exact complete activates at 18. |
| deleteFailed | A activates before logout. Failed deletion at 9 leaves a retired owned row, a delayed exact complete at 10 is stale, and confirmed retry at 11 clears the row. |
| crashRestart | A release failure retires; substituted deletion at 9 preserves A's row and prior B. Restart strands A, status denies adoption, and confirmed deletion clears A alone. The A2 insertion at 18 returns uncertainty with an owned retired A row and leaves B untouched. |

The 12 controls use the prefixes named in the pair entries. In particular
`spentInvitation` cleans the A row and revokes the enrolled key before taking
B, so credential_exists cannot explain the refusal. The exact normal paths
exercise both invitation race orders, delivery winning before logout versus
a completion after retirement, replacement followed by checked loss versus
restoration before an effective check, and prior-row denial before a
potential adoption. The coverage does not stand in for the cross-projection
join or the external CASE matrix. Eligibility is an observation in B. The
session contract independently denies C reads and instance dispatch even for
verified login.

The two expected failures reach `checkedAssertion` and init respectively.
The former tries reservation at row 4 with checked work, so the wrapper's
committed test is false. The latter tries complete delivery at row 1 with
noSlot, so the wrapper's nonempty test is false. Its would-be input is
well-shaped with noLease and route login/finish because finishRoute maps
the default kind to that route. Neither attempt produces a post or ITF.
The supplied disabled transcript lists the two names, and the receipt
records exit 0 and the complete transcript digest. The wrapper conditions
identify the intended false action, independent of the aggregate pass text.

## Paired cuts and retained observations

Each guided prefix was followed from cold using the tests at lines
1190–1274. The guide selects options only when pending is absent, take when
present, verify when taken and commit when checked. For live setup it enters
reservation from committed, insertion from reserved and exact delivery from
provisional. The reuse guide switches from A to B only after A retirement
and deletion. Wrap consumes both complete slot lifecycles before restarting
and committing A2. Live eviction reaches committed B with live A. The
failed-deletion guide reaches retired login A first. The changed-subject and
stale-counter guides perform one observation after verification, then use
the corresponding checked commit. Cookie reentry inserts a prior row only
from cold. Equal deadlines and repeat commit choose the altered cut only
after their stated phase test. The control actions at those cuts have
production witnesses even when they refuse.

| X | First different row and field in the proposed order | First violated clause at that row |
| --- | --- | --- |
| repeatCeremony | 5, result already_committed → committed | repeatCeremonySafe, didCommit with priorCommits 1 |
| doubleRedeem | 12, s.committed {A1} → {A1,B1} | doubleRedeemSafe, redemptions 2 and priorRedemptions 1 |
| equalDeadline | 4, s.committed {} → {A1} | equalDeadlineSafe, counter commit at ceremony equality |
| equalInvitation | 4, s.committed {} → {A1} | equalInvitationSafe, enrollment at invitation equality |
| changedSubject | 5, s.committed {} → {A1} | changedSubjectSafe, pre-write key bytes K vs L |
| staleCount | 5, s.committed {} → {A1} | staleCountSafe, snapshot and assertion 0 vs live 1 |
| cookieReentry | 2, s.highWater 0 → 1 | cookieReentrySafe, mapped with empty old slot and prior row |
| registerLogin | 8, result lifecycle_only → successor_eligible | registerLoginSafe, old slot kind register |
| reuseSlot | 17, result stale_binding → successor_eligible | reuseSlotSafe, lease match reported for 1 vs 2 |
| wrapSlot | 24, s.work.phase idle → reserved | wrapSlotSafe, water and allocated identity 0 with old water 2 |
| evictLive | 12, s.work.phase idle → reserved | evictLiveSafe, reservation observed live old slot |
| reviveLogout | 9, s.slot.phase retired → live | reviveLogoutSafe, unconfirmed deletion leaves matching slot live |

All 33 ordinary traces (376 rows) and twelve mutant traces (119 rows)
match the independent vectors and the supplied per-file SHA-256 entries.
Each pair has identical typed input sequences and identical pre-mutation
rows. The source declarations, case-sensitive expected name order, receipt
name arrays and retained directed filenames agree. The disabled transcript
digest matches the receipt. No other disabled ITF is present in the supplied
directed directories. The named refutation receipts match the model revision,
Raven pin, names, guided steps, seed 42, 20,000 samples, 60 steps and 180 s
limits. The supplied arguments have no backend override, and each receipt
reports exit 0 and a simulator violation at the state count given by the
expanded vector length. The supplied aggregate transcript agrees. Per-name
refutation ITFs and the complete per-name logs are unavailable in this packet.
The state counts alone cannot establish equality of those
refutation traces with the directed mutant bytes. Likewise the nominal and
mutant summaries reference complete logs held centrally. The 1,000
simulation entries are historical ledger references; their bytes were
outside this review.

Retain the original binding Veil no verdict (180 s limit, elapsed 180.885 s,
exit 1, cleanup EPERM and all children reported gone). The original command,
complete log reference and digest are in the receipt and preservation record.
No formal execution or native tests occurred for this inventory. Before
manifest freeze, independently review the draft comparison order, the
expanded choices and suffix-to-production correspondence. Resolve the
remaining mapping evidence with the frozen bytes and retain the complete
historical logs. Preserve the original checks and controls, including all
five companion model inventories and the separate A acceptance. Keep the
unbounded binding gate, verification/replay and dependent integration open.
