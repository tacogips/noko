# Independent browser join ledger

**Invariant.** In a history from empty tables, every protected effect has one
reachable producer with current authority, matching custody and route facts
at that effect's cut. Each transfer, proposal and actual result has exactly
one matching consumption. Prefixes never shrink or cross frames. Only full
delivery with successful release promotes a provisional slot, and only
verified login can activate next. Abort preserves credential commits and
accounts for the exact inserted hash until confirmed removal or explicit
unresolved debt. V renders only on its own current validated receipt.
B grants no C access, ordinary fallback or instance dispatch.

Design only at `a3743d4264d65d1bdaa0aceb4a611fb6aadc4845`. Zero joined,
execution or acceptance credit. Use [external cases](external-cases.md#join-ledger-and-remaining-obligations)
450–495 (EOF), its exchange rules and clause keys, [M](../../../docs/migration/browser-ceremony-models.md)
23–38, 70–74, 82–134, 169–175, 188–238, [Ssn](../../../docs/migration/browser-account-session.md)
235–385, 459–590, 673–795 and [remaining obligations](../proofs/binding/remaining.md)
including 159–177. Membership, behavior and projection evidence have distinct
authorities. A model row can constrain a projection only. It cannot supply
a missing operational decision. Use only inert synthetic worlds, no production
access, credentials, host probes or captured inputs.

## Additive scope and API

Propose one later review input `inventory/joins.json`. Keep all existing
files byte-identical. Bind the base revision above and exact paths and file
digests for the contracts, five coverage reports, assembly, cases, models,
adversarial, five witness notes, remaining obligations and model source and
import closure. Preserve each original reviewed revision, clause span and
digest. Pin cases to [assembly](cases-assembly.md) including its five section
and ID digests, 62,323,604 bytes and SHA-256
`0f7cace884c548e18e74a52c4079fe81e35804973211cabc7a93ef8d6241fde7`.
Use the directed inventory digest in remaining.md
`077845d3cf7d7b6182115d3f67b7957b4c9d99947131b7250973c15da405a0b2`.
Review and pin any additional digests separately before use. Never refresh
from a comparison target. Only approved complete sections can later enter
the sole ceremony.json expectation manifest by exact copy and external pin.

The first increment is **data only**, one root and the references in the
worked example below. No runner, generated traces, tooling or product edits.
The following is the typed review interface for that data and later batches.
Use immutable records with named fields, ordered tuples for lists, closed
tagged unions, and external-cases 39–89 serialization. Indices are zero-based
u32, ordinals of attempts and receipts positive u32, clocks canonical i64
decimal ns, wide IDs and byte endpoints canonical u64 decimal. Keep original
source types in referenced rows. Id is a case-sensitive synthetic ASCII
identifier, never an authority value. Use separate nominal types for distinct
ID domains. Brackets denote ordered lists.

```text
Source = (path:RelativePath, revision:GitId, sha256:Digest, clauses:[Span])
Index = u32
JsonPointer = (source:RelativePath, path:RFC6901)
Fact = (authority:Span, field:Id, value:Value[Id|bool|u32|Time|Wide])
Span = (key:Id, first:u32, last:u32)
Case = (family:Matrix, id:Id, census:u32, join:Id|Index)
Local = (case:Case, section:Setup|Steps|Prefix|Target|Receipt|Cleanup|Followup,
         position:u32, occurrence:u32, actor:Id, cut:Id, pointer:JsonPointer)
Model = S|V|B|H|P
Row = (model:Model, run:NominalName, index:u32, edge:Id|Init)
Anchor = Directed(row:Row, relation:Candidate|Incompatible) | SourceOnly(model:Model, clause:Span, operands:TypedInput)
       | GapRef(Id) | Unrelated(clause:Span, reason:Id)
Value[T] = Known(T) | Absent | NA(clause:Span, reason:Id) | Open(gap:Id)
Key = (route:Route, incarnation:Owner, index:u32, generation:Wide,
       request:Request, loan:Loan, attempt:Ordinal, cut:Id, ceremony:Ceremony,
       challenge:Challenge, kind:Kind, subject:User, credential:Credential,
       algorithm:Algorithm, keyImage:Image, hash:HashLabel, slot:Wide,
       ceremonyEnd:Time, invitationEnd:Time, sessionEnd:Time, staged:Time,
       sendEnd:Time, frame:Frame, start:Wide, end:Wide, length:Wide,
       intent:Intent, receipt:Ordinal)
Ref = (history:Id, sequence:u32, port:Id)
Cut = (sequence:u32, local:Local, key:Key, arrival:u32, release:u32,
       input:JsonPointer, expected:[JsonPointer|Fact], produces:[Id], consumes:[Ref],
       anchors:[Group], gaps:[Id])
Partner = (local:Local, target:Ref, relation:Candidate|Incompatible, reason:Id)
Group = (model:Model, refs:[Anchor])
History = (id:Id, root:Case, parents:[Id], cuts:[Cut], partners:[Partner], gaps:[Id])
Gap = (id:Id, at:JsonPointer, missing:Id, authority:Span, needed:Id)
Reject = (id:Id, at:Ref, field:JsonPointer, change:Id, first:Ref, reason:Id)
Ledger = (version:1, scope:AbsentStatusOne|CeremonyRoots, sources:[Source],
          histories:[History], gaps:[Gap], negatives:[Reject])
inspect(sources:ReadOnlyBytesByPath, proposed:Ledger) -> Open([Gap]) | Invalid(Reject)
```

Every Key member wraps its stated type in Value. Route is the seven classes
below, Kind register/login, Algorithm ES256/Ed25519. Matrix is one of the
five exact section names. TypedInput uses models.json declarations and
explicit inapplicable operands. Pointers resolve only within the named
pinned source (case pointers in cases.json). Index joins use the case's
link, never implicit census position. A port names a cut output or the
reserved whole-cut location `self`. An occurrence counts repeats of the same
actor/cut within that section from zero. Each local cut has five ordered
anchor groups S,V,B,H,P, each a nonempty list in projection order (encode
`anchors` as their concatenation, one tagged group per model with its list).
Unrelated requires a reason per nonparticipant. A missing required row is
a gap. No wildcard matches, implicit defaults or equal-open comparisons.
Transcribe the worked facts missing from source tables as Fact values
in expected, citing the independently pinned plan and underlying clause.
Span keys are unique across sources. Encode records as objects and unions
as single-key objects named for the alternative, including scalar type
tags for Fact values. Use literal strings for enum members. Never point
expectations at observations.

This is a pure review contract, no success or execution variant. Inputs
belong to the caller, borrowed only during inspection. Return immutable
owned diagnostics containing safe IDs and positions only. Fail closed on
decode, allocation, missing pins or partial results. No retained views,
runtime data, network, service, clock, files beyond supplied bytes or
concurrency. Keep comparison outside all product packages as with the
separate A driver. Review syntax and pins first, then exact census, ordered
occurrences, producer edges, typed operands and postconditions in that
order. Compare structural controls also on privately decoded copies after
pin validation to prove the intended rejection beyond a digest mismatch.

## Exact census for later expansion

Use the ceremony order below as an independent obligation list. Each cell
gives the **complete** row index in ceremony_matrix.cases for ES256 register,
ES256 login, Ed25519 register, Ed25519 login respectively. A dash has no
such root. Append the ordered suffixes below within each cell. Materialize
every ID and cut separately in census order, never store a range as a row.

| Route / variant | ER | EL | DR | DL | Direct predecessor, same algorithm and kind |
|---|---:|---:|---:|---:|---|
| registerOptions/new |1130|–|1246|–| none |
| loginOptions/new |–|1188|–|1304| none |
| enrollFinish/new |1138|–|1254|–| registerOptions/new/complete |
| loginFinish/new |–|1196|–|1312| loginOptions/new/complete |
| mappedStatus/mapped |1148|1206|1264|1322| corresponding finish/new/complete |
| signedOut/unmapped |1156|1214|1272|1330| none declared, old hash provenance open |
| signedOut/absent |1164|1222|1280|1338| none |
| logoutAck/mapped |1172|1230|1288|1346| corresponding finish/new/complete |
| logoutAck/absent |1180|1238|1296|1354| none |

Case ID `ceremony_matrix/joined/algorithm/kind/route/variant/suffix`,
join ID `join/ceremony_matrix/route/algorithm/kind/variant/suffix`.
Suffixes in order are complete, firstLoss, resumedLoss, receiptLost,
receiptTruncated, receiptDelayed, receiptCancelled, releaseFailedFull,
then firstLossCleanupRetry and resumedLossCleanupRetry for finishes only.
Expect 28 of each common suffix and four of each retry, 232 roots,
104 direct predecessor references, 3,900 local cut occurrences before
predecessor expansion. Each options completion has ten direct dependents,
each finish completion sixteen. No parent on 128 roots. Resolve recursively
in a distinct isolated history per root. Share only the proven same launch
within one history. Never replay launch to reset identity or state.
Include actual preparation, options receipt, prompt, credential callback
and new finish request, then validated finish and matching cookie transport
before mapped follow-ons. Preserve identity across the options/finish intent
but distinguish requests, and require separately justified subsequent intent
and callback identities. A repeated label `intentA`, generation 1 or receipt
1 in local rows does not settle cross-request identity. A control or cleanup
from a parent cannot destroy required state or silently disappear. Require
reviewed occurrence boundaries for embedding and separately retain the
whole parent including its own follow-up.

Resolve [ceremony](ceremony-coverage.md) via tables.caseColumns, position
through each indexByCase into entries, setupSequences, ordered stepRows,
before/after snapshots, cleanup and followup. Match cutRefs element i to
actor, cut, i and exact join ID plus `/actor/cut`, and projectionRefs to
links in original order. Preserve both joins citations. Independently
transcribe this local order (dot separates actor and cut).

* Start S.launch V.request S.head S.frame H.loan B.consumeLoan.
* Options add B.options. Status adds B.status. Logout adds B.retire
  P.delete B.consumeDeleteResult, with absent and confirmedAbsence on
  the absent branch, zero row removals there.
* Finishes add B.take B.verify B.proposeCommit P.credentialCommit
  B.consumeCommitResult B.reserve B.proposeInsert P.insert B.consumeInsertResult.
* All add P.stage P.first. First loss offers refuseAfterLoss. Resumed
  loss starts partialHeaderOffset1 then P.firstRelease successPending,
  H.handbackPending H.continuationLoan P.resumed refuseAfterLoss.
  Both loss patterns include their retry suffixes. Otherwise fullBytes
  then P.release success except failure on releaseFailedFull.
* Add B.settlePublish with Aborted on either loss or failed release,
  Complete otherwise. On abort add B.cancelOptions for options or
  B.retire P.delete for finishes. Confirm deletion except busy on retry
  histories, where B.queueDeletion B.refuseFurtherIssue P.cleanupRetry
  B.consumeCleanupResult follow.
* End H.handback B.cleanup, then V.invalidate only for receiptCancelled,
  V.receipt always, V.subsequentRefusal only for releaseFailedFull.
  Receipt is lost on both loss patterns and receiptLost, truncated,
  delayed or cancelled on the corresponding variant, validated otherwise.

This order indexes **local offers**. Preserve all gaps between them.
In particular B.settlePublish names result consumption. Distinguish that
from final settlement after H handback and collection. Do not swap the
head cut_order B_settle/H_handback with its delivery_branches handback/settle
or treat one as proof of both. Require independent review of granularity
and order before matching. Attach additional required occurrences separately
with their own source and order, never insert them as witnessed local steps.

## First increment and independent oracle

Freeze only root 1222, `ceremony_matrix/joined/ES256/login/signedOut/absent/complete`,
no parents, 14 local cuts numbered 0–13. Its join is
`join/ceremony_matrix/signedOut/ES256/login/absent/complete`.
The algorithm and login axes name fixture context only. Setup sequence
13 says launchB and preparePopulationByPriorOperations. Counter K remains
7, bystander V unchanged, grant empty. Population construction, full
snapshots, debt and slot state remain open. Never set these as initial
values. Preserve ordinary cleanup and freshLogin follow-up separately.

| i | Local cut and literal offer | Independent constraint or missing witness |
|---|---|---|
|0| S.launch empty | Empty launch through parse, ceremony mount, preflight, exact bind, election, publish, ready worker then announce. S missingFetch_run 0–8 is a launch reference only. |
|1| V.request intentA | V advisoryStatus_run 0–4 captures empty, scrubs removed, ready, explicitSecureTop status, ticket 1 active, statusGet. Require actual document delivery and scrub before request. |
|2| S.head admitted | GET /api/v1/auth/status, localhost, absent Origin and Cookie, same_origin/same_origin/empty, zero announcement, no forbidden fields. S missingFetch_run 14 has lifecycle_head, no effect. |
|3| S.frame complete | complete_zero, lifecycle_admitted, no byte effect, handoff (inc_a,1,1,status) at S 15. Rows 9–13 are five refused heads, so 14–15 cannot follow 8 as a directed trace. |
|4| H.loan exactTuple | Require park, submit and take, credit 0→1. H writableReturn_run 1–4 reaches status, lease (1,1,1,1), subject U. No absent subject or index 0 there. |
|5| B.consumeLoan once | Require actual transfer from 3 via 4 exactly once. No B loan consumption row. |
|6| B.status absent | B cookieStep 750–755, statusDecision 382–396, hash none, rawClass absent, before, acquired store and host from empty slot yields signed_out, none, unchanged. Source-only example. |
|7| P.stage ownedFrame | Require signedOut/absent selection, staging success and offset zero. P signedOut_run 1 instead selects unmapped. |
|8| P.first fullBytes | One current attempt, one full call [0,length), no continuation. S 16 and P signedOut_run 7 are separate analogues only. |
|9| P.release success | Reverse release succeeds. P 8 is Complete for unmapped. No absence lock list inferred. |
|10| B.settlePublish Complete | Consume actual 9 once, zero promotions, no activation. B deliverDecision 363–375 requires provisional finish and cannot stand here. |
|11| H.handback matching | Exact return then collection, credit 1→0. H parkReturn_run 8–9 follows extra access and refusal probes. |
|12| B.cleanup wipeAndRelease | Require completed settlement, wipe and release once, no session creation or deletion. |
|13| V.receipt validated | Absent next headers and signedOut statusEnd on same active ticket, settled complete, no detail, advisory, render, prompt or accepted next. V advisoryStatus_run 8–9 uses ticket 2 after advisory userV, incompatible with 1. |

Use ownerA, index 0, generation "1", ticketStatus, framesignedOut, intentA,
attempt [1], receipt 1 and the exact NA reasons in the tuple. Keep full
endpoint open (wireAndDom). At each i arrival and release equal i, inputRef
1222, faultLabel joinedHistory, occurrence open productionAnchors,
expectationRef open reachability until 13 then 1222. Require decision
Complete, effects [], every dispatch column zero **in that expectation**,
all three view flags false. Do not turn those zeros into whole-run counts.
For this scope set history ID to the join ID, section Steps, position i,
occurrence 0. Record these required ports as obligations only. In
`a.name→b` cut a produces name and b consumes that exact Ref.

```text
0.ready→2   1.request→2   2.head→3    3.frame→4    4.loan→5
5.admitted→6   6.decision→7   7.frame→8   8.call→9   9.result→10
10.disposition→11   11.return→12   1.intent→13
```

Keep gaps for document and preparation before 1, physical handoff and
credit at 4, proposal and lease check at 8, collection at 11, settlement
at 12 and independent receipt input at 13. No server completion edge to
13. These ports describe required matching, never actual observations.
Resolve these four partner comparisons explicitly.

* [Head](head-coverage.md) rows[2326] `head_matrix/cookie/status/absent/absent`
  decision step 0 input 17 to 2–3 and 6. absentStatus expects 200 signed_out,
  null user, identity/next/set_cookie absent, only lifecycle dispatch 1.
  Candidate classification only. Keep all 61 head_candidates occurrences
  across seven lists separate from the 74 tuple_join deficit rows.
* [Publication](publication-coverage.md) signedOut shard absence-clean,
  `publication_matrix/signedOut/absence_clean/before/first/full` census
  44503, links **48847**, setup 15, route 21, factors 10459, steps 23491,
  joinCuts 1642. Setup segment 1 positions 0–3 correspond to admission,
  loan, consumption and selection. Target 4–7 acquireOnce, finalFence,
  targetSyscall, release correspond to 8–9, target 8–10 to result,
  handback and separate settlement. Receipt 1 and cleanup 0 are independent.
  Expect expectation 12699 Complete/Complete, priorSend 0, targetSend 1,
  preventedTarget 0, completeDelivery 1, terminalAbort 0, release ok.
  Keep pairedSide 44469 distinct. Bystander setup, absenceLocks, receipt,
  clocks and wire still need reconciliation.
* [Custody](custody-coverage.md) `custodyJoin/route/signedOut/first/attemptWins`
  setup 20–27 includes prior login and logout, tuple unmapped, steps 0
  followed by latchLoss at 1. Reject as absent clean partner.
* [Installed](installed-coverage.md) `installed_matrix/joined/signedOut/ES256/complete`
  SendFirst and Receipt are comparison sites only. HashU, index 2,
  generation "3", TicketA and FrameA cannot fill this absent tuple.

## What each remaining cell still needs

Attach the common gaps and the union of applicable route, delivery and
partner gaps to **each** expanded history. Keep the original per-case
deficits, including those reached indirectly. Distinguish a missing
directed example of an existing action, a field or transition outside a
projection, an incompatible example and an unspecified contract literal.
None proves unreachability. Use models.json and the five *-witnesses.md
decoders for adversarial.json. Below, a stem denotes its exact `_run`
vector, row zero init, row n edge vectors[run][n−1] in that run's own
preceding valuation. Never splice shared edges, skip intermediate rows,
or promote a mutation, disabled attempt or source-only branch to a witness.
Compare all 47/37/137/55/48 leaves in S/V/B/H/P comparison order including
inputs, prior facts, results and effects, preserving sets versus lists.

**Common.** S account_selector.qnt with account_predicates.qnt, H
account_handoff.qnt, B account_binding.qnt, P account_publication.qnt and
V account_view.qnt start in different abstractions. S assigns generation
and ticket from one serial (362), no index and only two allocations.
Document plus options plus finish already exceeds that bound. H has two
generations, tickets through four and requires U or V even on unbound
work. Continuation changes the H ticket (writableReturn 5–10), while S
retains the staged lease. B uses current/retired, no index, abstract
subject and clocks. P has two symbolic identities, bystander already true,
one selected route from idle, offset classes 0/1/2 and no return from
done to select the next request. V has two intents and no network receipt
ordinal. None supplies an actual cross-model identity map. Require reviewed
per-occurrence refinement and concrete producer evidence for omitted fields,
including request versus fresh loan ticket, physical index versus binding
slot, and the browser document's own launch and send. Keep every finite
bound. Separate local runs from init are references only.

For each request require the same current S head and complete frame,
parked H loan, take and unique B consume. For body continuations distinguish
pre-frame custody from admitted consumption. Bind every worker operation
to matching outstanding custody, including each resumed attempt. Record
proposal → fenced operation → actual result → B consumption separately for
commit, insert, delete, retry and publication (including Pending). Require
one proposal and one actual decision per occurrence, even when prevented.
No second effect for S lifecycle_bytes or H protectedAttempt. Check exact
old/new values, slot reservation and cleanup credit, immutable frame, offset,
deadline, owner and image facts at the effect itself. Preserve applicable
store, DB, host, final exclusion order, one acquisition each, reverse
unwind even on failure, no poll with locks. Compare offered versus executed
calls and exact release result. Require matching handback, collection,
credit release, final settlement, wiping and independent healthy control.
Any missing event needs an explicit open port. Do not assume a no-op.
Observe loss versus mere substitution, latch before further work, no
revival on restore. Preserve pending-loss winner, accepted logout priority,
drain before join and join before freeing. Never use a stopped owner for a
successful follow-up.

**Route-specific anchors.** Resolve literal /api/v1/auth/ suffixes and
methods from the case. Use S postRoutes and json_complete with room
(226–247, 385–403) as source possibilities only. Require exact Origin,
metadata, cookie, body and frame. For head partners use step 0 of each
listed head_matrix suffix. Check admission and mapping separately.

| Class | Candidate head and local references | Missing link or decisive exclusion |
|---|---|---|
| registerOptions | cookie/registerOptions/localhost/absent, V inviteRegister 1–6, B enrollOnce 1, P registerOptions 1–8 | Require actual unused invitation, enabled U, matching challengeA and pending A deadline, validation before prompt. P selection imports pending. B lacks explicit send-abort cancellation. |
| loginOptions | loginSchema/emptyObject, V verifiedLogin 1–6, B issueLogin 1, P loginOptions 1–7 | No subject or deviceID. S loginDevice 10–13 refuses present/null, cannot supply success. Need valid {} frame and pending receipt/cancel bridge. |
| enrollFinish | cookie/registerFinish/localhost/absent, S statusBody 15–17, V inviteRegister 7–9, B enrollOnce 2–7, P enrollDelivery 1–22 | S uses exact cap, V renders userV versus U. Need same verified registration bytes, locked unused invitation and fresh time, single redemption and enrollment, real insertion and lifecycle-only promotion. |
| loginFinish | cookie/loginFinish/localhost/absent, S closedReads 9–11, V verifiedLogin 7–9, B issueLogin 2–10, P loginDelivery 1–22 | B verifies zero and probes eligibility then pending, not the 7→8 literal. Require original assertion and handle, exact key and counter recheck, committed increase, provisional login and only then successful delivery activating next. |
| mappedStatus | cookie/status/absent/canonicalAlone, B registerOnly 8, V advisoryStatus 4–6, P mappedStatus 1–9 | Require actual prior promotion for each kind. P imports mapped, V has canonical next headers and userV. Require matching name, advisory only, no next. |
| signedOut | absent example above or cookie/status/absent/validUnmapped, B oldRow 1–2, P signedOut 1–8 | Prior hashB cannot supply hashOld provenance. Need actual prior operations leaving no live mapping. Neither absence nor prior DB row permits adoption. |
| logoutAck | cookie/logout/localhost/canonicalAlone or absent, V verifiedLogin 10–12, B deleteFailed 8–11, P logoutAck 1–14 | Require synchronous invalidation, {} POST, matching retirement and cancellation then confirmed deletion or confirmed absence before clear. B failed deletion with late delivery and retry cannot supply clean success. P mapped selection imports retirement. Absent requires separate confirmation, no invented row. |

Both finishes require take once before verification, exact subject snapshot,
fresh under-lock deadline checks, confirmed credential commit, reservation
then confirmed insertion of the same hash, no promotion on partial send.
P rows 6/7 and 13/14 distinguish effect and release, 15 stage, 21/22
send and release. B commit and insert each compress the proposal/result
boundary. P selection cannot prove prior verification. Require separately
reviewed fixture bytes for both algorithms, concrete issuance and bystander
history, clock samples, actual locks, lengths, dispatch counts and barriers.
No authorization to seed B's initial abstract key or P's imported state.

**Delivery-specific anchors.** Compare all offsets as half-open intervals.
Before a winning loss the clean comparison must actually reach the target.
First loss prevents attempt 1 at [0,0). Resumed loss requires a real
[0,1) header byte, successful unlock, Pending consumption, handback,
collection, writable poll, fresh submit/take then prevention at [1,1)
on attempt 2. Preserve original five-second limit. Neither target earns
syscall coverage. Require the loss event, order and actual unwind even
when local steps omit them. P lossFirst 3–4 is registerOptions only,
revokeResume 23–30 is revocation, S localLost and restoredLost concern
document delivery. No route substitution. Pair before/after and clean
publication IDs separately, e.g. loginFinish/ownerLoss/before/resumedPartialHeader/full
under publication_matrix (steps 7190, link 16178). Do not assume matching
prefix size, fault or cleanup from that suffix. Preserve independent
short, EINTR, EAGAIN, zero, fatal, deadlines, races and contention cells.

For rows 1146/1147 and 1204/1205 and their Ed25519 counterparts require
one take, verification, credential commit, reservation and insert, zero
promotions, exact retirement, busy delete with zero removals, retained
hashA alone, blocked issuance, then one successful exact removal on retry,
empty debt and unchanged bystander. Enrollment stays redeemed, login
counter remains 8 from 7. No second commit. In 1205 positions 16–20 are
the prefix through refusal, 21–27 abort through cleanup consumption,
28–30 handback, cleanup, lost receipt. P cleanupRetry 15 fails formatting
before any send, 17–22 only illustrates busy through retry. B abort_clean
collapses deletion. Neither witnesses this history. Compare
`custodyJoin/retry/loginFinish/resumedBefore/busy/beforeIssuance/deleted`
steps 0–4 and cleanup 0–2. It returns and collects before retry, uses hU,
and needs a matching loan account. Publication cleanupDelete before
boundedBusyRetry and drainRetry require fresh handoff. Installed joined
loginFinish/ES256/cleanupRetry has Handback and Receipt before RetireAndWipe.
Keep each order distinct and open pending reviewed compatible histories,
including who can retry after loss. Check both finishes and both schedules.
Failed, uncertain, substituted DB, absence and crash require their own
outcomes. Never claim clean abort without confirmed cleanup.

**V independently.** Record intent, callback ticket, receipt ordinal,
headers, chunks, validation end, invalidation and subsequent refusal
separately from server events. Track prompt, advisory, detail, next and
usability independently. No partial render, stale callback effects,
Set-Cookie reads, successor persistence or spend. Preserve uncertain
enrollment and unconfirmed logout on applicable loss. Rows 1199–1202
still promote server-side, with no new render or client acceptance at
the indicated lost, truncated, delayed or cancelled observation. Delay
alone supplies no final outcome. Require actual invalidation before
cancelled receipt. V partialBody, lateFinish and logoutLost constrain
only their own events. Conversely 1203 accepts and renders once in V,
zero server activation or promotion, confirmed deletion, no usable
binding and clearing on subsequent refusal. P releaseFailure 21–22
shows Full then CleanupPending, no client receipt. Require the actual
follow-on refusal producer and independent V clearing. Keep analogous
release failures for all routes, including cancellation of pending
options and no reversal of confirmed logout. Resolve precise callback
schedules, schema, DOM and receipt branches independently.

## Rejection and acceptance

For root 1222 freeze single-change negatives against its literal copy.
First error locations use original sequence numbers. Missing frame at 3,
extra consume after 5, stage moved before status at 6, duplicated idle
before 8 and a refused head substituted at 2 fail at the first changed
occurrence. With shape intact, break 4's link to 3 (missing producer),
consume 9 twice at 10, change generation at 4, substitute P unmapped at
7 as exact, change frame or offset at 8, drop successful release evidence
at 9, or source 13 from 10 instead of V. Reject at the named receiving
cut. Require the corresponding gap if evidence was already missing.
Never reject a correctly labelled incompatible reference as a claimed
match. For later roots remove 1196's parent, swap commit and insert,
seed stage, change each applicable tuple field singly, reuse the first
loan at 1205:19, reset prefix at 20, replace hash at 23, delete bystander
at 26, omit consumption at 27, or infer activation from receipt at
1203:18. Reject at first broken obligation, including a refusal before
the intended fault. Validate all references, ordered differences both
ways, multiplicity and negative controls independently. Reject missing,
extra, stale, relabelled, reordered, cyclic, dangling, malformed or
truncated data and unsupported stutter. No pass from counts alone.

Preserve all 60,213 CASE rows, section-specific controls and deficits,
including all 49,094 publication links, 430 custody joins, 51 open
allocation frontiers, 46 installed joins and separate wire controls.
No static reference closes any of them. Require independent review of
cross-family mappings, missing hooks, allocation occurrences, wire geometry,
raw fixtures, combined fault precedence, ownership and races before freeze.
No new state machine or exact algorithm in literal lookup and review.
A later change introducing transition semantics needs a separately
reviewed invariant, Quint simulation, verification, refutations and
current replay first. New exact arithmetic needs its Lean theorem and
proof before dependent Odin. No such changes proposed here.

Binding exhaustive Veil **still has no verdict**. Preserve bcb-pos1.summary.json
and bcb-pos1-safe-step.log, 180 s timeout, 180.885 s elapsed, exit 1,
cleanup EPERM. No identical retry or replacement by preservation proof,
directed evidence or joins. Keep web.safe timeout open. Preserve the
binding translation, proof closure and audits, AccountBounds and companion
guards, AccountPort, AccountAuth and native vectors. Keep all 133/10/46,
179 recordings and 2,160 rows, five simulation sets (12345, 1,000 × 60),
unbounded verification and Rust-first named refutations (42, 20,000 × 60),
mutation divergences and disabled attempts. Retain independent A fixture,
37/5/10, 1,000 × 40, launch, ledger and replay.

Only the coordinator owns execution, unchanged evidence reuse and complete
log paths, digests and final exits keyed per remaining.md. Preserve all
engine, timeout and concurrency rules. Dependent work stays blocked.
Separate current typed replay from init, joined native observations,
packed V in JavaScriptCore and offline headless, asset reproduction,
relocated installed acceptance, existing exact inventories, package and
importer checks, fatal bad memory, address and thread sanitizers, safety,
package boundaries, check modes, migration ledger, default and release
web gates and independent reviews. Full suite once at final integration.
No checks run for this design.
