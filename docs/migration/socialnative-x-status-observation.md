# X status observations and open acceptance decisions

Design only against `2388c9b4`. Keep [socialnative](socialnative.md) lines
24–43, 58 and 156–158, [X completion](xcompletion.md) lines 514–609,
730–746 and 826–870, [X integration](x-integration.md) and the
[execution amendment](socialnative-x-execution.md). Keep v1 operations,
all existing limits, seals, formats, authority and publication boundaries.
A tuple below gives exit, category, confirmed count and durable. The JSON
phase is a separate ordinal. A peer request, a synced receipt and a published
saved result are three different observations.

## Evidence and ownership

`.riela/incoming/xdiag-attach1.log` identifies driver SHA-256
`354d042bfe80d83e262da4cbfb545c50c3a9bdf3c3e3d7f58285a4cce5dde876`.
The diagnostic caught assertions. No integrated terminal exit is recorded.
Do not infer a passing case, the winning process, a particular lock failure
or journal contents from that transcript. Paths below are relative to
`odin/connectors` or `tests/socialnative/x` where evident.

| Observation | Decision |
|---|---|
| Lines 34–38, same approval, one POST | Conflicting race oracles. Preserve fail-closed production and both checks pending owner decision. |
| Lines 39–47, pending FINALIZE and processing lookup | Required read in the original apply. Keep the separate reader and operand-free local status fixture correction. No evidence here of a missing GET. |
| Lines 47–53, reopened Partial | Durable prefix with no record at the next ordinal. Prefer the existing per-ordinal bit. The original true assertion conflicts with the model and remains blocking. |
| Lines 54–63, legacy OAuth1 | Independent failure before an observed request. Keep open separately. |
| Flat posts | Unresolved category contract from the execution amendment. No new verdict in this log. |

The independent journey owner keeps the original assertions runnable and
reports each discrepancy. Add isolated controls so later legs are observable
even when the unchanged integrated run stops. No catch-and-pass, retry until
a favorable interleaving, replacement of raw results with later status,
driver normalization, or relaxation to a set of convenient answers.
Only the shared execution owner may change journal or locking behavior.
The X owner handles binding, wire construction and projection. Neither
owner can resolve a contradictory acceptance contract by editing one side.

## One approval, two applies

`journeys.py:207–263` uses writer xw, 18/create_post, selection id,
`{"text":"Hi"}`, correlation concurrent, one preview and the same approval
in two processes. Lines 260–261 require at least one `0 Complete 1 true`
and every result either that tuple or `2 Denied 0 false`. The original
`e70b2738` already required this. The log instead pairs `1 Unknown 0 false`
with `0 Complete 1 true` and shows one POST /2/tweets, zero unexpected and
zero outstanding replies. The later exact body check at 263 was not reached.
`7575bb62` changed the preceding stale-login setup to rotate from an active
observation and added denial of ungranted 19. It did not change the race.

The reviewed invariant requires one physical submission at most and zero
from the loser. It does not classify every loser as denied. In
`soceffects/execute_darwin.odin`, execute authenticates the exact preview,
plan, times and confirmation, then checks Consumed **before** submission_lock.

* With Consumed missing, `intentstore/files_darwin.odin:lock_private`
  returns the same negative descriptor on nonblocking contention, unsafe
  storage or open failure. A failed lock gives Unknown. A contender that
  saw Missing can also acquire after release and lose create-once consumption.
  A failed create or close cannot certify denial.
* Verified matching consumption including launch goes through status. During
  consumption, action claim or an outstanding phase claim, reopen can lack
  evidence and report Unknown. After matched synced completion it can return
  the identical Complete receipt. A bad parent, launch or damaged record
  never licenses a send. A real authority refusal remains Denied.
* `93671a12` added `x/execution_regression_darwin_test.odin:62–69` and
  `x/execution_tls_darwin_test.odin:190–227`. At +299 the first caller holds
  the real lock at Before_Consume and synchronously invokes the same apply.
  The second **must** return exit 1 Unknown. This directly conflicts with
  applying line 261 to that schedule. Blocking would strand the first caller.
  The separate `tests/soceffects/probe.py:205–210` race uses two approvals
  for Instagram. Keep its Complete/Unknown pair and single request too.

**Decision required.** Prefer retaining the native observation. If the owner
ratifies it, add a separately named, event-controlled overlap fixture with
the exact Unknown tuple, one winner and the journal checks below. Preserve
the original two-process Denied/Complete assertion and demonstrate its
Complete/Complete path with an additional post-commit observer and its
Denied path with an explicit authority failure. These controls cannot close
the unrestricted race conflict. Any replacement of that oracle requires
explicit adjudication and independent review. Do not add Unknown to line 261.

If the owner instead requires a new production admission verdict, first
specify which proven busy event is refusal and how an already consumed
in-flight observation is handled. A typed busy result alone cannot cover
the latter or the stale Missing read. No blanket negative-FD mapping,
waiting, new lock order, second apply or changed status semantics here.
Before changing transitions require a reviewed Quint extension for two
processes, both reads of consumption, lock outcomes and release, expiry,
action and claim, crash and sync cuts, with duplicate-send, stale-consume
and false-certainty refutations and replay through the public executor.
Resolve the synchronous contention expectation explicitly first.

Keep the unforced race. Additionally hold the winner before consumption,
after consumption, after claim, at the peer before reply and after receipt
sync in separate runs. Record both raw headers and receipts, count one
Consumed, Action, Claim 1 and matched Receipt 1 on clean completion, one
exact POST with the authorized body and one live selected `{"id":"81"}`.
On release compare fresh status and identical consumed apply at +301 with
the winner's receipt, no replay or fabricated selected output. Keep unused
+299, +300, +301, rollback on either clock, stale login, changed plan,
wrong confirmation, wrong launch and lost status rights distinct. Keep
Before_Consume fault Unsent, post-consume ambiguity Unknown and changed
preview under a held logical action fenced. Retain all five irreversible
cases including loss, 429, numeric ID, redirect and After_Wire, their
Unknown status and replacement checks, canary exclusion and zero resend.
Keep lost-reply Unknown durable true, Before_Receipt Unknown false and
After_Receipt live Unknown false reopening Complete true on clean evidence.

## Three different media operations

`6d618a41` replaced related media.status with the dedicated reader pair
and removed file and related operands from local status. It added the byte
assertion and retained the original `durable=True` for every cut. Keep
the old missing-reader rejection and add explicit rejection of the old
misplaced grant and operand-bearing status, with zero traffic. Keep
`2388c9b4` bodyless 204 framing and its malformed-response controls.

1. For attached 18 bind xw with 18, 72, 77, 73 and 54, the exact private
   PNG and ordered read grant, and same-principal xr with 78/media.status,
   empty and exact 123 targets as applicable. Preserve current alias, role,
   subject, origin, client, scopes, generation, limits and policy roots.
   Preview sends nothing. Verify 4,194,401 bytes generated modulo 251,
   INIT once, multipart APPEND 0 and 1 of 4 MiB and 97 bytes, then bodyless
   FINALIZE for 123. A clean immediate success needs no GET and exactly
   one POST /2/tweets with hello and media_ids ["123"], selected id 81,
   `0 Complete 5 true`.
2. On pending, `soceffects/execute_phase` must first sync Pending Receipt 4
   under Claim 4, pass After_Receipt and reauthorize. Keep decide's Stop.
   The opted-in attached path enters `processing_locked` under the same
   lock. Standalone 54 stays separate. Verify the sealed step, prefix,
   evidence, ID and both bindings. Use `x/integration_media_darwin.odin`
   invocation_media_build_check and invocation_media_match_check with
   `media_processing_darwin.odin`. The builder's temporary Unknown supplies
   coordinates for wire construction only. The matcher receives the actual
   durable Pending. Do not manufacture evidence or treat the GET as a phase.
   Charge before sending, share at most ten polls per file across reopen
   within granted capacity, original deadline and cancellation. Clamp delay
   to 1–5 seconds for posts and 1–60 for DMs. Recheck primary and reader
   authority at send and publication. Require exactly one bodyless
   `GET /2/media/upload?media_id=123` here after the one-second delay and
   matching explicit succeeded. Only a synced Complete Resolution 4
   parented by Pending Receipt 4 can supply Claim 5's parent to the still
   live original apply after fresh checks.
3. `create_post --account xw --grant create_post --status ID` authenticates
   current main status authority before and after local reopen. Zero GETs,
   uploads or publications. Identical consumed apply only reopens evidence.
   Explicit `--reconcile ID` rebuilds the exact plan and grants, can poll a
   verified pending receipt under lock and returns reopened progress. It
   never receives authority to submit a suffix. Test subsequent status,
   reconcile and consumed apply after resolution with zero further dispatch.

The journey drains apply traffic at lines 630–632 before testing status.
Reaching 634 implies its count and GET assertion held for that iteration.
The empty peer at failure concerns the subsequent observation. It cannot
justify adding a status request. Compare independently captured apply and
reopen evidence with these cuts. All reopened rows acknowledge 4,194,401
bytes. Check both header and full JSON including phase.

| Cut | Interrupted apply | Fresh local status | Apply requests |
|---|---|---|---|
| Before_Resolution@4 | 1 Pending 3 true | phase 4, 1 Pending 3 true | four upload POSTs and one GET |
| After_Resolution@4 | 1 Pending 3 true | phase 5, 1 Partial 4 false observed, true required by journey | same five, no Claim 5 |
| After_Receipt@5 | 1 Unknown 4 false | phase 5, 0 Complete 5 true | same five plus one final POST |

The last row was not reached in this diagnostic. Retain the original apply
exit check and add exact cut assertions separately. `processing_darwin.odin`
write_resolution can sync then return a cut failure, leaving the live
caller Pending. Fresh reopen independently folds the resolution once.
`processing_tls_darwin_test.odin:86–110` exercises the shorter one-APPEND
analogue, including After_Receipt on pending before any GET, read-only
reconciliation, After_Resolution and After_Wire on publication. Keep those
counts and outcomes unchanged.

If an independent reproduction instead stops before the authorized GET,
trace the sealed FINALIZE ordinal through invocation_status_recipe, the
78 binding, exact GET seal, poll charge and transport entry. For a proven
X lookup defect restrict the repair to deriving the STATUS descriptor
from that authenticated FINALIZE and matching reader, including the
reconstructed recovery path. Require the same ID, byte prefix and audience
in both paths. Reject a non-FINALIZE ordinal, swapped reader or substituted
ID before dispatch. Never fall back to the writer or an arbitrary phase.
No such production edit is justified by the drained peer alone.

## Which record is durable

`soceffects/status_darwin.odin:reopen` applies receipt_progress, increments
confirmed once on Complete and keeps cumulative bytes. Scanning ordinal 5
clears durable and per-ordinal state before reading Claim 5. Missing gives
Partial with the prefix intact. The diagnostic JSON confirms phase 5,
confirmed 4, acknowledged 4194401 and false. `.riela/incoming/xframe-http2.log`
also records the false/true failure. No loss of four acknowledgments follows
from the absence of a fifth record.

`tests/socialproof/xfiles/x_upload_once.qnt:scanRow` likewise sets here.durable
false before the missing-claim branch. Keep after_receipt_run's explicit
false, resolution_cut_run and pending_reconcile_run's absent successor,
inline_pending_run's parent chain and all stop, corruption and budget cases.
The latter resolution witnesses derive the bit via scanRow even where the
expect clause omits it. The model has four and nine phases, no literal
five-phase fixture. Its README requires comparing durability in replay.
`probe_framing_test.py:check_append_receipts` already requires false at
the next missing phase after either APPEND, with exact byte totals.
Malformed APPEND instead has a durable Unknown receipt at phase 2,
confirmed 1, zero acknowledged, unchanged on status and reapply.

**Proposed fixture correction only after explicit owner resolution.** Split
the per-cut expected bit and check the complete JSON and header independently.
For After_Resolution require proof of the durable Receipt 4 and Resolution 4
and separately the missing Claim 5 and false current bit. Keep the original
true expectation recorded and blocking until formally superseded. Never
derive the bit from confirmed > 0, rewrite the driver, return phase 4, or
pretend a fifth receipt exists. If true is required as a prefix property,
halt for a separately reviewed contract, model, fault witnesses, consumer
audit and native replay before any change. Preserve the current bit and
all false controls even if a distinct prefix observation is later approved.
Audit publication in `x/execute_darwin.odin` which consumes durable Partial.
Never expose a final selection from an interrupted prefix.

Retain wrong parent, ordinal, correlation, launch, generation, wire, duplicate
resolution, invalid record, failed sync and missing claim/receipt controls.
Invalid chains stop Unknown. Missing resolution on Pending stays Pending.
Missing, Unknown or Unsent receipt resolutions remain claim-parented and
stop-only, including legacy behavior. A verified No_Effect stops Unsent.
Exercise denied, mismatched, absent, contradictory, failed and exhausted
polls, charged-before-crash, positive tenth reply, and revoked rights. No
unverified advancement, compensation, resubmission or saved host success
from family evidence alone. Keep all attachment bounds and both signers.

The legacy `attached_oauth1:666` saw `1 Unsent 0 true` at phase 1 with
five scripted replies unused versus `0 Complete 5 true`. A durable Unsent
receipt can follow a claimed but unentered exchange. Inspect claim, receipt,
restricted upload authorization and transport entry separately before
assigning a production cause. Keep both incomplete-grant negatives and
`6d618a41`'s explicit 72@xu and separate 78@xs. Its INIT expectation changed
from tweet_image to TweetImage per xcompletion and `soceffects/x_upload.odin`.
Retain lowercase for V2 and reject it on legacy INIT. Keep the two APPEND
regions (1 MiB then 97 bytes), four signed upload.twitter.com
requests and separately signed api.x.com post. Do not widen host access,
switch credentials or reinterpret this as a processing failure.

## Flat lookup remains blocked

Keep the earlier independent review hold in
`.riela/incoming/native-x-execution-review.json`. `read_and_local:324–342`
still requests 42,43 under xr/2 with the exact ordered framed policy target,
one bodyless GET /2/tweets, ids=42,43 and existing fields and expansions.
Only 42 returns with hidden text, result_count 1 and no errors. Retain
`0 Complete` and exact posts `[{"id":"42"}]` against the previously observed
`1 Partial 1 false`. The one confirmed page says nothing about coverage.
Both `x/execute_darwin.odin:read_decode` and
`x/reader_exchange_darwin.odin:143` mark a short set partial. Preserve
1–100 distinct 1–19 digit IDs, one page, 100 items, 16 MiB and 4096-byte
cursor bounds.

As documented in the execution amendment, historical a5e62e1 post_lookup
orders projected rows and post_availability distinguishes missing/unknown
from explicit failure. GraphQL projection of missing 906 with errors does
not settle the native flat exit or complete flag. Collect's maxPosts=1
deferral is a different operation. Require independent owner adjudication
of clean omission before changing either decoder or the fixture. If page
success is chosen, specify the coverage flag separately and review both
paths and saved consumers together. If incomplete coverage governs, require
explicit approval of the conflicting fixture change. No invented row,
synthetic error, changed request or hidden field.

Keep the four actual controls added in `93671a12` in execution_posts_controls
and execution_tls_fixture.py. Both IDs give Complete/one page/count 2/true,
explicit error for 43 gives Partial/one page/count 1/false, duplicate 42
and foreign 44 each give Partial/zero pages/no output. All have durable
false. Add the disputed clean omission as its own comparison across both
decoders. Keep search, collect, empty/local and digest legs independently
observable with their original grants and checks.

## Evidence still required

No compilation, tests or formal execution in this design. All gates remain
open. The coordinator retains the original failure logs and records revision,
inputs, complete foreground log path and final exit per isolated and integrated
offline run. Use synthetic loopback fixtures and fresh private processes.
Keep all existing package and importer, safety, sanitizer, mutation, negative,
formal, replay, saved workflow, independent review and final integration
gates. Preserve PS-X1–5, every fault and bound and the existing region proofs.
Byte arithmetic proofs do not decide result categories. Any transition
change needs reviewed model coverage and production replay first. A missing
verdict or unresolved history conflict blocks acceptance.
