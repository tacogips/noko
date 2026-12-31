# Native X observation decisions

Design against `bc8c7e7e`, subject to independent review. This amends only
the disputed offline expectations introduced in `e70b2738`. Keep that tree,
its inputs and failing predicates, the [execution amendment](socialnative-x-execution.md),
[prior observations](socialnative-x-status-observation.md), reviews and original
logs intact. Record each old predicate beside its successor in review. There
is no way for one observation to satisfy both conflicting literals. The
delegated decisions below relocate the positive claims to their proper
evidence and require the original inputs as additional exact tests. They
do not retroactively pass a run.

* Full requested coverage governs flat posts success. Resolve the category
  hold in favor of Partial on clean omission.
* Durability in v1 describes the current ordinal. Resolve the bit hold in
  favor of false at missing Claim 5 and require a separate positive proof
  at Resolution 4.
* Exact controlled overlap and settled cases are possible. The unrestricted
  process race remains a separate blocking conflict. Keep its assertion.

Keep [socialnative](socialnative.md) 24–43 and 156–158, [X completion](xcompletion.md)
514–609, 730–746 and 826–870 and [integration](x-integration.md) in force.
No production, model, API, format, launch, lock, authority, budget, scheduler
or validation change. X owns binding, signing and projection. Shared effects
owns execution and journal interpretation. Independent journeys own fixture
inputs and comparisons. Saved publication stays with the host.

## What was observed

Paths here are under `.riela/incoming`. Preserve these files even where a
new observation differs. Source paths below are relative to `odin/connectors`
and journey paths to `tests/socialnative/x`.

* `xdiag-safe4.log` 225–237 shows Unknown/Complete, one POST with zero
  pending or unexpected, and the all-results assertion at 271 failing.
  Then one GET, `1 Partial 1 false`, only id 42, count 1, all four optional
  page fields null and complete false against expected Complete at 499.
  Neither subsequent wire assertion ran there. Future order is submission
  order. Neither process ownership nor the losing branch is established.
* `xframe-http3.log` 1–21 reports the two APPEND groups then fails at
  867–868 comparing `1 Partial 4 false` with true. The loop already drained
  apply and checked request count and GET. This traceback gives neither
  authenticated disk contents nor the full status JSON nor the later cut.
  The earlier JSON in the prior design is corroborating history only.
* `xdiag-safe4.log` 144–149 records isolated legacy success after two Invalid
  controls. Keep the prior OAuth1 failure separately. `xdiag-total1.log`
  includes a saved stream diagnostic TypeError and other isolated terminals.
  Both diagnostic headers identify driver
  `f711cc553a7101ec4dc7d1301bfa0e791c6fe97169eb99e7dda81332fd7bd9c2`.
  Neither establishes an integrated verdict or equivalence to this checkout.
  Older attach, framing and review artifacts referenced by the prior design
  are absent from this incoming set. Preserve their references and holds.
  `native-x-equivalent-obligations.json` is a conditional proposal, without
  execution evidence.

Compare raw four-field headers (exit, category, confirmed, durable), every
frame, process termination, peer transcript and journal separately. The
driver prints the returned code. A process exit alone cannot certify it.
Use fresh private synthetic accounts, roots and loopback peers. Independent
cases must run even when an earlier assertion blocks the integrated journey.
Collect evidence before asserting, preserve all failures and fail the group
on any mismatch. No normalization, catch-as-success or selective reruns.

## Posts coverage

The original two-ID request and clean one-row response stay together.
`x/execute_darwin.odin:read_decode` and
`x/reader_exchange_darwin.odin:reader_decode_report` check membership and
uniqueness before testing cardinality. Provider problems independently mark
partiality. In `soceffects/session_darwin.odin:read_pages` an accepted,
authorized page increments history before the partial stop. Invalid roots
fail decoding earlier. Historical availability, GraphQL projection and
collection deferral do not confer native complete coverage. Reject the
planner's clean-page Complete proposal. It would also affect saved success.

For each row use xr reader 2/posts, select id, exact ordered
`noko.x.policy-target.v1` frame over 2 and the listed strings. Verify one
bodyless GET to api.x.com /2/tweets, exact ids in order, all field lists,
expansions and encoding against `execution_tls_fixture.py:LOOKUP` for flat
lookup, correct audience, no extra query, retry, journal effect or pending
reply. Use the corresponding independently specified reader wire on the
reader path. Give returned rows unselected text and matching result_count.
No errors except where specified. Each output ID below means exactly one
object with only that string id, in the listed response order.

| Requested | Returned | Flat header | Output IDs | resultCount | complete |
|---|---|---|---|---|---|
| 42,43 | 42,43 | 0 Complete 1 false | 42,43 | 2 | true |
| 42 | 42 | 0 Complete 1 false | 42 | 1 | true |
| 42,43 | 42 only, clean | 1 Partial 1 false | 42 | 1 | false |
| 42,43 | 43 only, clean | 1 Partial 1 false | 43 | 1 | false |
| 43,42 | 42 only, clean | 1 Partial 1 false | 42 | 1 | false |
| 42,43 | 42 and error for 43 | 1 Partial 1 false | 42 | 1 | false |
| 42,43 | 42,42 | 1 Partial 0 false | no frame | — | — |
| 42,43 | 42,44 | 1 Partial 0 false | no frame | — | — |

Use the original `unselected` text and meta 1 for both the disputed case
and its fully covered singleton. Require exactly `[{"id":"42"}]` there.
For the error use `{"resource_id":"43","title":"Not Found"}` in errors.
Also isolate errors with both valid roots and a provider problem, expecting
Partial with one accepted page, two rows and false. Verify exactly posts,
pageInfo and complete for flat selection. pageInfo contains resultCount and
null nextToken, previousToken, newestId and oldestId. No hidden text,
invented failure or placeholder. Require zero written bytes for invalid
roots. Keep malformed, budget and projection failures separate.

Retain `execution_posts_controls` unchanged. Drive both real decoders on
identical bodies, including the error list versus its absence. Exercise
flat `execute` and direct `reader_execute` on flat operands for comparable
output. Assert reader accepted page/items and partial flag at the exchange,
one physical request separately, and the reader wrapper's own zero confirmed
and false durable on return (it constructs category and written only).
Keep projected invocation tests with their own selected shape and availability.
Two calls through the same flat decoder give no cross-check. Keep 1–100
distinct IDs of 1–19 digits, one page, 100 items, 16 MiB, 4096-byte cursor
and all boundary negatives. Retain search including query and token escaping,
collect including maxPosts=1, empty/local, owner, digest and saved checks
with their own grants. Never change the shared search expectation.

## Durable prefix and current phase

`soceffects/execute_darwin.odin:execute_phase` publishes Pending before
processing. In `processing_darwin.odin:write_resolution`, After_Resolution
is reachable only after Durable creation. Its cut can still return failure
to the live caller, leaving Pending. In `status_darwin.odin:reopen`,
receipt_progress sets true and increments once for Complete Resolution 4.
The next iteration sets phase 5 and clears durable before checking Claim 5.
Missing returns Partial retaining bytes and count. This agrees with
`tests/socialproof/xfiles/x_upload_once.qnt:scanRow` and the missing successor
controls in `probe_framing_test.py`. Neither a positive count nor a GET
certifies a synced record. Header and JSON expose the same observation.

Keep `journeys.py:attached` with private PNG bytes i modulo 251, 4194401
bytes, pinned ordered file grant, xw 18/72/77/73/54 and same-principal
xr 78 with exact empty and 123 targets as applicable. Keep all account,
origin, role, client, scope, generation, policy and limit checks. Missing
reader, old misplaced related status and operand-bearing local status each
fail before traffic. Preview is silent. Verify each apply's ordered upload
POSTs against the independent body fixtures, including initialize image/png,
tweet_image and total, multipart segments 0 and 1 of 4194304 and 97 exact
bytes with bodyless 204 replies, then bodyless FINALIZE for 123. Preserve
malformed framing controls. Immediate success has zero GETs and one final
POST /2/tweets with `{"text":"hello","media":{"media_ids":["123"]}}`,
`0 Complete 5 true` and only selected `{"id":"81"}`.

For pending require synced Pending Receipt 4, After_Receipt, fresh authority
and the same submission lock. Keep the phase decision Stop. Only opted-in
processing may poll. Verify sealed FINALIZE, prefix, audience and both
bindings in the X builder and matcher, using actual Pending for matching.
Charge before dispatch. Require one bodyless GET /2/media/upload?media_id=123
after the one-second delay and explicit matching succeeded. No extra phase.
Only the still-live original apply with fresh checks can continue from
synced Resolution 4. Keep standalone 54 separate.

Each cell below gives the full header followed by JSON phase. Require exactly
one receipt frame with category, phase, confirmed, acknowledged 4194401 and
durable matching that cell, no selected output. Keep the interrupted exit
check and strengthen it independently. Count requests before status.

| Cut | Interrupted apply | New-process local status | Requests | Journal after apply |
|---|---|---|---|---|
| Before_Resolution@4 | 1 Pending 3 true / 4 | 1 Pending 3 true / 4 | 5 | Pending 4, missing Resolution 4 and Claim 5 |
| After_Resolution@4 | 1 Pending 3 true / 4 | 1 Partial 4 false / 5 | 5 | durable Complete Resolution 4, missing Claim 5 |
| After_Receipt@5 | 1 Unknown 4 false / 5 | 0 Complete 5 true / 5 | 6 | Resolution 4, Claim 5 and Complete Receipt 5 |

### Independent positive evidence

Require a test-only inspector in the shared effects test package against
the **same actual directory and synthetic key** after the writer exits.
Use private journal primitives without exporting keys or adding production
inspection rights. Do not reuse Instagram-only inspect_upload. Record cut
arrival independently in the fixture fault callback before returning false.
For the positive case require both that exact After_Resolution event and
fresh verified storage. `intentstore.create_once` requires full payload sync,
successful close and directory sync. `journal_darwin.odin:record_read` also
syncs on verification, so a surviving file alone cannot prove original sync.
Fail on missing events, failed close, sync, bad authentication or uncertain
publication. Keep crash and ordinary cut runs distinct.

1. Pin the private directory and fixture identity. Enumerate expected leaves
   and multiplicities, including lock and poll records separately. Authenticate
   each expected record with record_read, checking kind, magic, MAC, exact
   intent, plan, subject, rights, generation, launch and related fields against
   the fixture and approval. Match Preview to confirmation, Consumed to
   Preview tag and the logical Action to Consumed. Claim 1 also descends
   from Consumed. Check each ordinal, sealed wire, correlation, evidence,
   receipt parent and previous complete tag independently of status output.
2. Check INIT and both APPEND receipts, cumulative bytes 0, 4194304,
   4194401. Claim 4 follows Receipt 3. Authenticate Pending Receipt 4
   under Claim 4, the single charged poll bound to it and, where present,
   exactly one Complete Resolution 4 with parent **Receipt 4 tag**, same
   wire, ordinal, launch, correlation 123 and bytes, nonempty matched
   evidence for the scripted success. Compare independently to the peer
   and sealed recipe. Assert durable at ordinal 4 explicitly on this
   evidence, including the true intermediate receipt_progress observation
   before stepping forward. Never manufacture a shorter preview.
3. Require actual Missing (ENOENT) for Claim, Receipt and Resolution 5
   in both no-send cases. Invalid is a failure. For the last cut require
   Claim 5 parent Resolution 4 tag, matched Receipt 5 and no duplicate
   resolution. Compare independent fold, fresh status and consumed apply.
   Operand-free status reauthorizes before and after and never polls.
   Reapply never sends. In a separate pending recovery exercise explicit
   reconcile with the exact rebuilt grants, one further charged successful
   poll, no suffix and phase 5 Partial false. After resolution status,
   reconcile and reapply add zero requests and leave the chain unchanged.

Keep the shorter processing TLS cases, both APPEND crash cuts (live Unknown
false, next missing Partial false with exact bytes), malformed APPEND
(phase 2 Unknown true, confirmed 1, bytes 0 across all three observations),
pending receipt cut before GET, After_Wire, failed sync and actual crash
witnesses separately. Require wrong parent, ordinal, launch, generation,
correlation, wire, duplicate and corrupt chains to stop without advancement.
Preserve missing receipt, Unknown and Unsent claim-parented stop-only
resolutions, legacy behavior, unresolved Pending and verified No_Effect
Unsent. Keep denied, absent, mismatched, contradictory, failed, exhausted,
charged-before-crash and successful tenth poll, revocation, original deadline,
cancellation, granted capacity, ten per file across reopen and 1–5 second
post and 1–60 second DM clamps. Keep all attachment bounds, both signers,
legacy grant negatives, TweetImage, 1 MiB plus 97 and split audiences.
No prefix may fabricate final selection or saved success. Retain the durable
Partial publication guard and both host fences.

## Same approval in two processes

Keep `serious_outcomes` 262–273 unforced, with both futures, at least one
`0 Complete 1 true`, every header that or `2 Denied 0 false`, one request
and write_wire. Retain the exact predicate from `e70b2738` 241–251 as a
separate unresolved obligation. Never add Unknown to that set. A fortunate
Complete/Complete run cannot resolve the universal claim.

### Why process start cannot classify it

The driver calls x.execute directly. Both standalone callers have the same
approval and no separate saved launch. In `soceffects/execute_darwin.odin`
35–83 the verified preview comparison precedes the Consumed read, which
precedes submission_lock. Consider these clean schedules with identical
inputs and one eventual successful sender.

1. Both read Missing. B loses nonblocking lock while A holds it. B returns
   Unknown phase 0. Alternatively B pauses after Missing until A closes,
   acquires the lock and loses create_once with Exists, also Unknown phase 0.
   `intentstore/files_darwin.odin:lock_private` also collapses unsafe files
   and open errors into the same negative descriptor as contention.
2. B reads matching consumption and calls status. An absent Action gives
   Unknown phase 0. After Action but before a receipt, missing Claim 1 or
   an outstanding Claim 1 gives Unknown phase 1. Verified complete receipt
   gives Complete even while A still owns the lock. A reader during record
   creation can encounter invalid evidence. Failed authentication, IO or
   close can also produce uncertainty without a clean contention witness.
3. B can start first and reach Consumed last. A response can be delayed
   after the deciding read. The same final chain, peer transcript and
   return order can accompany distinct decisions. Even phase 1 alone
   cannot distinguish missing from invalid evidence. The existing negative
   fault callback cannot report all reads, lock causes or publication results.

Thus neither process overlap, an empty losing peer, final success, elapsed
time nor the category itself determines the required branch. A proved
refusal requires its own denial evidence. The preexisting synchronous
Before_Consume regression in `x/execution_regression_darwin_test.odin` 60–69
and `execution_tls_darwin_test.odin` 190–227 requires exit 1 Unknown at
+299. Waiting would block the owner. Independently, a second process
entering during a held POST must see an unresolved consumed apply under
healthy storage. These cases refute universal Denied/Complete without
assuming that synchronous reentry and independent launch are identical.

### Exact controls that can be added now

Use fresh instances of the same xw 18/create_post vector, text Hi, select
id, correlation concurrent, silent preview and one exact approval per pair.
Use two actual driver processes with independent pipes and a single pinned
store. Label each process before invocation. Associate the sender with its
Before_Wire event and connection at the loopback peer, independently of
stdout. Record ordered event acknowledgements on a separate test channel.
Never change operands, headers or the clock to identify a sender.

* For genuine overlap start A alone. Capture its full authorized POST at
  the peer, signal received and hold **before any reply bytes**, outside
  the peer mutex. Keep the peer able to detect a second connection while
  held. Verify the authenticated prefix through Claim 1, absent Receipt 1
  and Resolution 1. Start identical B only now. Require B to finish and
  be reaped before release, `1 Unknown 0 false`, JSON Unknown phase 1,
  confirmed 0, acknowledged 0, durable false, no selection or wire entry.
  Separate authorized status while held gives the same receipt. Recheck
  unchanged prefix and absent receipt. Release once, return the sole
  scripted success, join A and require its clean result. Timeout, early
  release, duplicate connection, missed event or failed cleanup fails.
  Bound waits by existing deadlines, release on failure and reap all owners.
* Separately hold A with a test callback returning true after release at
  Before_Consume, After_Consume, After_Action_Claim, After_Phase_Claim@1
  and After_Receipt@1. Require B's return before release in each case.
  Check the corresponding authenticated prefix at each barrier. The first
  two give B `1 Unknown 0 false` phase 0, the next two the same header
  phase 1, the last `0 Complete 1 true` phase 1 with receipt only. Before
  consumption local status is Unsent on this unused clean intent. Keep the
  actual interrupting false callbacks separately. Repeat with process roles
  exchanged. A lock-failure cause remains unproved without lock evidence.
* For settled delivery run B after A's physical exit and verified receipt.
  Require two Complete headers and byte-identical receipt frames, only A
  selected. Separately start a contender with independently known wrong
  confirmation against a valid preview, require `2 Denied 0 false`, phase
  0, zero confirmed and acknowledged, no selection, claim or dispatch
  by that caller. Keep a current-right refusal and unused expiry denial
  independently. These exercise the original alternatives without calling
  a changed confirmation an identical authorized race.

For each successful pair verify exactly one authorized JSON POST /2/tweets
to api.x.com with only `{"text":"Hi"}` and the original content type and
body checks, no unused script or unexpected requests. Exactly one live
`0 Complete 1 true` sender with phase 1, confirmed 1, acknowledged 0,
durable true and selected `{"id":"81"}`. Count live selections separately
from Complete observers. Use the same fresh authenticated inspection as
above for one Preview, Consumed, matching logical Action, Claim 1 and
Complete Receipt 1 with correct parent, wire and matched evidence, no
resolution or extra effect. Compare fresh authorized status and identical
consumed apply at +301 to the winner's receipt bytes alone, no new sends,
claims or selected frames. Capture these checks even on the failing
unrestricted sample. Later results never replace either raw return.

### Minimum further evidence for the unrestricted sample

Before proposing a replacement require a separately reviewed, passive
test-only trace of the actual decision operations in each process. Bind
events to invocation, pinned store and intent, local sequence and matching
record tags. Capture both consumption reads, preview and authorization
checks, actual nonblocking lock result including immediate error and bound
file identity, lock ownership and release, create_once Durable/Exists/
Uncertain, action, claim, receipt and resolution read states, sync, close,
transport entry and peer connection. Require causal ordering across
processes where classification depends on it. Keep inputs private and
events loss-detecting. No extra decision reads, injected scheduling,
derived category events or production authority. Existing cut points alone
are insufficient. Feasibility and independent trace integrity remain open.

Derive a single expected result **before comparing stdout**. Bind verified
contention to the other owner, or verified stale Missing plus Exists to
the winner's exact consumption, for phase 0 Unknown. For matching consumed
status replay the actual authenticated read sequence against the barrier
cases above, including phase 1 Complete only on matched durable evidence.
Require Denied for a witnessed explicit refusal, with no send. An unexpected
refusal on the clean fixture fails its premises. Ambiguous order, missing
events, damaged or transiently unreadable records, uncertain IO or unmatched
ownership cannot pass as a clean race. Exercise those separately as fault
cases. Refute a forced Unknown after settlement, false denial on IO, wrong
phase, second sender, fabricated selection and stale or unrelated tags.
Even exact attribution would explain an old failure. Superseding the
unrestricted predicate still needs independent review and explicit resolution.

Decline the planner's conditional per-intent launch lease for this correction.
It creates a new right to refuse before reading Consumed, changes what an
already consumed observer sees and requires a trustworthy distinction
between independent entry and synchronous nesting. A CLI wrapper misses the
driver. A second flock can exclude nested calls. PID, fixture flags and a
generic failed descriptor prove no such right. A typed busy result alone
misses stale Missing and consumed overlap.

If independently required as product behavior, open a separate shared-owner
proposal first. Specify exact pre-consumption admission, verified private
leaf identity and Busy versus IO, noninherited ownership, nested observation
without inherited send rights, lock order, fresh reads after acquisition,
release, close failure and crash recovery across all entrants. Preserve
logical action exclusion, status, reconcile, saved and non-X paths.
Require reviewed additive Quint transitions for two owners plus nesting,
both reads, clocks, claims, send, publication, sync cuts and restart,
mutual exclusion, no stale consume, no nested or denied send, no false
certainty and no host success from family evidence. Require reachable busy,
synchronous Unknown, settled Complete and crash witnesses, refutations
for early release, IO-as-Busy, duplicate send and false completion, then
simulation, model checking and public native replay before adoption.
No such change is authorized here.

## Remaining gates

Preserve the different-approval Instagram race, changed-preview action
fence, unused +299/+300/+301, both clock rollbacks, stale login, ungranted
19, wrong plan, launch and confirmation, lost status rights, Before_Consume
Unsent and post-consume ambiguity. Independently check loss, 429, numeric
ID, redirect and After_Wire, each Unknown with one exact request, no
canary, retry or replacement send. Keep lost reply Unknown true,
Before_Receipt Unknown false and After_Receipt live Unknown false reopening
Complete true. Keep every unrelated journey assertion and historical fault.

Independent review must compare old and new claims, inspect evidence
independence and leave unresolved cases blocking. No implementation,
compilation, execution or verification here. Actual branch, winner, body,
record integrity, later cuts, full journey outcomes and integrated exit
remain unverified. Coordinator retains PS-X1–5, existing four- and nine-phase
witnesses, region proofs, all mutations and negative controls, replay,
package and importer checks, safety, sanitizers, saved workflow and final
integration. Add a five-phase native witness and explicit false successor
checks alongside resolution_cut_run and pending_reconcile_run, retaining
after_receipt_run and inline_pending_run. Challenge double counting, wrong
parent, false successor durability and resumed suffix. Record revision,
inputs, full foreground log path and terminal exit for each future check.
Missing or incomplete evidence leaves the gate open.
