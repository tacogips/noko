# Gate A durable HTTP host

First design for independent Neon review. Approval and verification remain open.
The [reviewed contract](noko-workflow-http-grants.md) applies in full with
one correction to its durable fence. Reserve **NOKOHTP1** (eight ASCII bytes)
exclusively for HTTP. V4 (NOKOHST4) belongs to monitored sessions. Never
reinterpret it, NOKODRV1, NOKOHSR1, NOKOPLN1/2/3 or any legacy magic as HTTP.

## Invariant and boundary

For each durable `rs.Key = (identity, ticket, attempt)`, a worker start or
issue requires consumption of the unique Right from an acknowledged matching
Dispatch. At most one POST, one committed successful result and one collected
sample can follow. Collection implies that exact success. Neither restart,
new ownership, slot reuse nor uncertain delivery can restore the Right.
An admission refusal changes no durable state and performs no worker effect.

Add `runhost.execute_with_turns(req, platform, turns, ctx, usage, a, out) -> int`
with the existing Request, Platform, allocator, Report and exit rules,
borrowed `[]fr.Turn_Request`, independent `fr.Turn_Context` and optional
`^fr.Usage_Collector`. Keep plain execute and absent grants unchanged.
Empty typed inputs confer nothing. Reject partial contexts, mixed local,
model-switch or profile grants, question plans and unused HTTP inputs.
No HTTP via legacy Grant, authored configuration or fallback.

Keep Session, execute_run, execute_reopen, drive, dispatch_one, deliver and
the existing Effect_Pool. Share the checks, owned preparation and turn_job
of `flowrun.run_with_turns` via minimal typed pool bridges. Running that
standalone scheduler inside drive would bypass the durable fence. Attach
the admitted plan, session clock and checked durable identity to the worker
before start. Keep HTTP selection ahead of child creation. Use the active
httpgrant ledger, issue, dispatch and release APIs. No alternate transport,
coordinator, event loop or changes outside runhost and necessary flowrun
bridges. Preserve scheduler isolation and all existing package gates.

## Shipping transport and test seam

Production `httpgrant.dispatch` is the only exported dispatch. It uses
`public_preflight`, and `httpturns.check_binding(.., .Public)` returns
`.Public_Unavailable` while `PUBLIC_TRANSPORT_READY` is false. Turn requests
accept only the five fixed HTTPS bases. So the unmodified shipping host, after
admission, Dispatch, consume_start, issue and Held, finishes early with zero
redemption, zero POST, no success receipt and no collector row. It then
completes through the existing failure path, never retrying. This fail-closed
result is the required shipping behavior and is tested as such. Never flip
the readiness flag, add an alternate transport or touch httpgrant or httpturns.

Activated checks (success receipts, `job_usage_copy`, `Usage_Collector` rows,
Unknown_Commit resolution, crash and reopen) use a bounded, test-only
synthetic worker seam owned by odin/flowrun and odin/runhost. It is a
`when ODIN_TEST` procedure field on the host-side worker bridge that replaces
only the final settle step with a private synthetic settlement carrying
counted redemption, POST, receipt and usage events. It keeps real admission,
manifest, ledger issue, store, pool, join and collector paths. Production
builds cannot select it and no persisted data can name it. Port changes and
ceiling changes are manifest checks only. Transport faults (429, failed close,
lost response) are exercised as synthetic settlement outcomes in this seam
and are not claimed as httpgrant or httpturns coverage. Real loopback
transport and public readiness belong to those packages or Gate B.

## Session clock adapter

The worker and httpgrant `adapter.Clock` must not use `session_clock_now`
unchanged because it returns 0 on loss and ignores boot identity. Add a
host-only adapter that, on every sample, reads `platform.now_ms` and
`platform.boot_uuid` and compares the boot value with the admitted `s.boot`.
Any read failure, boot change or sample below the admission `start_ms` returns
`max(u64)` (matching httpgrant dispatch) and trips the worker revocation probe,
so expiry and revocation refuse. Reject `start_ms == 0` at admission. The
ledger floor is therefore at least the admission start before the first issue,
and a lost clock is never accepted as timestamp zero on a fresh ledger.
Acceptance forces clock loss and boot change before first issue, between issue
and dispatch, and in flight, and observes refusal with no redemption or POST.

## Seal before creation

1. Check the complete pinned plan before creation or any job. Require one
   request and independent offer per selected agent node, at most
   `fr.MAX_TURN_NODES` (16). Reject duplicates, unknown or uncovered nodes,
   conflicting handles, incompatible projections and invalid templates.
   Reuse turn_request_ok and the production resolver for exact provider,
   model, destination, Turn/Text, NoTools, Deny_All, zero features, empty
   launch fields, consent, linked revisions, restricted launcher, isolated
   workspace and explicit matching HTTP permission in every ceiling.
   Enforce all Gate A bounds including stream ≥ twice result and result
   ≤ 4096. Never repair an invalid request by clipping it.
2. Freeze private copies in canonical node ID byte order. SHA-256 the
   domain NOKOHTP1, manifest schema 1, count and rows in fixed schema order.
   Frame every field and row with a big-endian u32 byte length. Use exact
   string bytes, fixed-width big-endian integers and explicit enum, mask
   and presence values. Check field bounds before comparing or copying,
   checked sums and a fixed total cap derived from 16 maximum schema rows.
   Reject overflow, unknown bits and noncanonical values. Never hash struct
   memory, pointers or map iteration order.
3. Include run ID, stable plan and execution IDs, clock ID, broker issuer,
   node selector, complete request template, exact endpoint and generated
   target, all requested limits, policy consent and every ceiling including
   IDs, revisions, permissions and limits, launcher and workspace constraints,
   and opaque offer issuer, ID and generation. Bind live owner epoch, probe,
   lease and actual prompt separately at dispatch. Never persist prompt,
   credential, usable handle, callbacks, raw configuration or manifest.
4. Put that digest in the existing fingerprint slot. Use the pinned plan
   policy construction with HTTP magic, source digest, instance pin and
   policy_digest over fingerprint, boot, effective limit, start, deadline
   and existing flags. Seal identity.policy before st.create. Keep binding
   size, immutable source and pin checks, V1 replay, fixed record layouts,
   operation tags, old fingerprints and codecs unchanged. No side journal.
5. Decode exact size and domain only. Recompute policy from stored header
   inputs and verified source and pin. On typed reopen recompute the entire
   supplied manifest and compare before recovery or mutation, even on a
   terminal head. Missing, changed or conflicting data fails closed without
   journal or receipt repair. Preserve read-only inspection and authenticated
   cancellation without conferring dispatch authority. No fresh HTTP on
   Resume or Continue here. Reconcile from committed state only.

## One dispatch and settlement

* In dispatch_one reconstruct reservation_input and project the exact step.
  Before proposing Dispatch select a free slot and checked next generation
  and revision without creating a Right. Validate the actual nonblank UTF-8
  prompt without NUL, effect, sealed request and independent consent again.
  Keep the full identity and pin beside httpgrant.Identity. Use actual run,
  plan, current owner epoch, execution, exact names and indices, checked
  one-based step and node IDs, ticket serial, slot generation, key.attempt
  and proposed dispatch revision. Reject zero required IDs, overflow,
  aliases and stale projections. Never substitute serial for the latter
  durable counters. Check ticket, Attempt and adapter projections.
* Preflight capacity, owner, binding, cancellation, revocation and matching
  broker lease without redemption. Check the whole identity, handle, route,
  clock and expiry. Use one monotonic admission clock and earliest absolute
  run, lease and granted end through queue and worker. Reject missing,
  backward, overflowing and expired samples including equality. Recheck
  remaining limits and live authority before issue and reservation. No
  speculative issue, hold, redemption or pool start.
* Only advance through rs.prepare and st.append. Require acknowledged
  success, exact successor stamp and live Dispatched key at that revision.
  A refusal, no-op, substituted stop, conflict or unknown creates no Right.
  Reinspect ownership and head, recheck pin and binding and resample stop
  immediately before consume_start. Use the exact refusing sample for
  Poll or Clock_Lost. Spend once against the captured owner and generation.
  Definite start failure follows existing Internal completion. Never retry.
* One stable ledger per session. Issue and dispatch the checked offer and
  independent Authority once. Preserve progress refusal, sticky cancellation
  and revocation through waits, writes and publication. Retain exact first
  failure, stop cause, status, possible write, cleanup and uncertainty
  independently. Require actual settled, published, resolved success under
  Gate A including one attempt, clean close, validated text and normalized
  usage. Every Held exit finishes once. Quarantine failed settlement.
* Join before reading. Match job, HTTP evidence, spent Right, run, owner,
  ticket, key, generation, attempt and dispatch revision before deliver.
  Recheck stop around publication and staging under existing priority.
  Discard stale or stopped uncommitted output. Preserve a private checked
  job_usage_copy after join before slot reuse or drain can invalidate it.
  Only the coordinator calls usage_collect with that snapshot after proving
  the exact Complete/Success record and matching receipt and result digest.
  A generic Committed return is insufficient. Preserve missing versus zero,
  exact duplicate suppression and conflict latching. No recovery sample.
* Unknown commit stops and drains all jobs. Resolve once against the prior
  stamp and exact proposed revision and digest. Only conclusive matching
  committed success can consume the pending snapshot once. Otherwise
  discard it. Preserve conflicts and reconcile receipts only from committed
  evidence. No launch from resolution, no retry after Dispatch even with
  missing receipt or no proven send. Reopen counts a committed result once
  and reports usage absent. Late stop cannot retract a commit.
* Keep allocator-owned immutable strings, ledger, slot inputs, probe and
  clock contexts alive through physical join. Borrow callbacks through
  return and events only during emission. Release owned outcomes once with
  the originating allocator, drain before freeing session state, unwind
  partial allocations and close descriptors on every exit. Keep only
  approved result bytes and bounded evidence on existing surfaces.

## Integration at `8560d038`

Keep one execution path behind `execute_with` and `execute_in`. Preserve
control and rerun guards, CLI observation, historical reads, window and
derived binding checks, error precedence and cleanup. Only explicit typed
input can select HTTP. Reject mixed monitored progress and HTTP before
creation. Keep `NOKOHST4` on its legacy stall policy and `NOKOHTP1` on
the pinned plan with limit `min(req.max_steps, admitted.max_issues)`.
Revalidate source, instance, limit and exact typed manifest on reopen.
For busy typed cancel reject window and foreign bindings and check the
digest inside the verified binding branch before placing any marker.

Window paths return before the typed manifest checks, so each needs its own
typed denial. In `execute_run`, `s.typed != nil` with `req.durable_window`
reports `denied` immediately before `window_run`, before any store, pin,
binding, driver or job exists. In `execute_reopen`, `s.typed != nil` with a
window binding reports `denied` beside the `s.guard != nil` denial, before
`window_reopen`. This covers Status, Cancel and Resume with no window pin or
journal read, recovery, receipt repair or marker. Existing identity, decode
and mode errors keep precedence. Untyped window behavior is unchanged.

Preserve reservation order and lowest ready item selection. After spending
the Right, start each agent through exactly one of `effect_pool_begin_evidence`,
`effect_pool_begin_turn` or `effect_pool_begin`. Keep the token counter independent of
per-slot turn bindings. Clear stale turn pointers before ordinary or
monitored start. Preserve one Started notification per armed token, bounded
evidence, scalar outcomes and per-job drain then force. Pool stop wins.
Retire tokens after join and unwind failed starts without exposing a live
slot. Join all workers before releasing progress or turn state.

Sync the monitored engine image and stage progress before journal append.
A staging error aborts the append. Mark pending HTTP usage proposed only
for the exact prepared successful completion. Replay committed reservations
in journal order without charging again, renewing deadlines, starting work
or reconstructing usage. Preserve the original stop sample and store errors.

Keep `graphdoc` independent of the host. The public consumer uses a bounded
file snapshot or `graphdoc/local` for at most one confirmed session status
read after dispatch, even on failure. Neither target grants repair, launch
or HTTP authority. Keep bounded reads through EOF, response envelopes and
single release of responses and SDL with the caller allocator.

### Integration acceptance

* Pair a valid monitored run and a synthetic typed run with mixed input
  denial. Check stale callbacks and stops across slot reuse, sibling
  isolation, progress staging failure and unchanged marker on bad cancel.
  Reopen twice after uncertain append and compare head, remaining budget,
  receipts, issue and collection counts with uninterrupted execution.
* Call `execute_with_turns` with typed input on a durable window Run and
  require `denied` with no store. Against an existing window run, require
  `denied` for Status, idle Cancel and Resume, and refusal of busy Cancel,
  with unchanged files, no marker and zero jobs. Set `durable_window` to
  match each operation so mode checks cannot mask the typed denial. Pair
  these with the same untyped window controls.
* Compare file and runtime consumer output and exits with the CLI, including
  unavailable status and oversized input. Require zero reads on rejected
  runtime documents and no retry on reader failure. For unsupported shipping
  HTTP forms including standalone, durable, loopback and descriptor-only,
  require failure with unread pipes, no store, result or sentinel disclosure.
  Gate A stays local and synthetic. Gate B stays closed.
* Verification owns preflight and serial `verify:workflow-http`,
  `verify:graphql-document`, `test:flowrun` and `test:runhost`. Retain the
  [acceptance matrix](../../tests/httpgrant/acceptance.md), Lean proofs,
  independent Quint traces, deterministic production replay, mutation and
  import controls and allocator checks in debug and `-o:speed`. Native crash
  checks cover the durable host beyond ledger replay. Record final exits
  and complete log paths. Missing evidence leaves acceptance open.

## Acceptance plan

Use private synthetic fixtures only. Pair denials with activated controls
through the real typed host, pool, ledger, store and collector.

| Check | Required observation |
| --- | --- |
| Ordinary bindings and replay | Byte-identical legacy and pinned fixtures, unchanged local and no-grant behavior, no HTTP calls. Reject foreign, truncated, unknown and swapped magic. |
| Manifest and admission | Reordering equivalent rows preserves the digest. Change endpoint, port, ceiling even above requested limits, handle generation, revision, source or pin individually. Reject before mutation. Exercise missing and conflicting offers, bad projections and limits, refusal and no-op with unchanged head and zero downstream calls. |
| Shipping transport | Unmodified `httpgrant.dispatch` after issue and Held returns `.Public_Unavailable`: zero redemption, zero POST, no receipt, no collector row, no retry. |
| Activated grants | Through the test-only synthetic settlement seam, exercise all five rows with exact synthetic target, prompt and model. Count one issue, hold, dispatch, redemption, POST, success receipt and actual collector row per accepted attempt. Check nil collector, absent fields, zero and conflicting samples. |
| Races and failures | Race two slots, stale run, generation and revision, cancellation and revocation at queue, progress, return and commit. Check first fault, expiry equality, failed close, invalid usage, 429 and lost response. No failed publication or retry. |
| Crash and reopen | Interrupt either side of Dispatch and Complete. Resolve committed, absent, conflicting and indeterminate proposals. Reopen twice with matching and changed inputs. Count records, sends and collector rows across sessions. No second attempt or reconstructed usage. |
| Ownership | Inject allocation and start failures, reuse buffers, check join ordering, leaks, descriptor closure and synthetic sentinel absence from persisted metadata and diagnostics. |

Riela verification owns diff, vet and serial focused native checks. The
coordinator retains all integrated Lean, Quint, ITF, mutation, replay,
package, real CLI and full test gates. Shared ledger facts and replay are
independent evidence. Require final status and complete log path per check.
No live calls, DNS, real credentials, production readiness or Gate B claim.
