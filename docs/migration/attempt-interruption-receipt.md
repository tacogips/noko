# Definitive interruption of a watched Codex attempt

Design for native implementation and independent review at Noko `0af2b5f3`.
This narrows the evidence question in [durable recovery, sections D and E](noko-attempt-watch.md).
The coordinator supplied the baseline observations. This is a source review only.

## Invariant

A fenced attempt may contribute **no outstanding effects** through this new path
only when the real driver accepted a matching interrupted terminal for this
turn, no tool or unresolved send could have produced effects, checked cleanup
consumed the child status, and the owner joined and retired this exact worker.
The receipt says nothing about success or permission to launch. An absent,
stale, contradictory or uncertain observation adds no authority.

In the supplied offline run, nudge succeeds. Handover and rerun reach the
matching `turn/completed` with `status = interrupted`, then end in `.Lost`.
The inner prompt returns `.Cancelled` with successful cleanup, no reported
tools and no unknown outcome. In `odin/adapter/run.odin` the success-only
`machine_turn_completed` correctly stays false. `flowrun.scalars_of` further
requires all success evidence and clean teardown. Consequently
`runprogress.job_scalars` has no terminal receipt, `map_job` yields unknown
effects, and `recovery.stop_confirmed` denies teardown and latches uncertainty.
The missing fact is the terminal class discarded at the inner prompt boundary.

## Miko owns the protocol fact

Add one allocation-free query in Miko's `codex/observe.odin`, alongside
`observe_peer`. Proposed surface in the separate dependency change follows.

```odin
Interruption_Receipt :: enum u8 {Unavailable, Interrupted_No_Tools}
observe_interruption :: proc(handle: rawptr) -> Interruption_Receipt
```

Return a copied value only. Keep `agent.Driver`, `Turn_Result`, errors, options,
existing observations, success, retry, wire behavior and model transitions
unchanged. No prompt data, identifiers, handles, diagnostics or usage escape.
The query does no polling, reads, writes, cancellation, callbacks or cleanup.
It may be repeated on the same returned prompt before close.

* Only the serialized owner of a successful non-nil `codex.driver` open can
  supply that exact live handle. Nil yields unavailable. A raw pointer cannot
  validate its own provenance. Foreign, stale, concurrent and closing handles
  are outside the API. Never probe them, even in tests. Before prompt and
  inside a synchronous event, steer or cancellation callback return unavailable
  (`busy` or no completed decision). Observe immediately after the sole inner
  prompt returns, before close starts or scratch is released. Never read the
  handle after close. A copied enum survives close.
* Require the open, unclosed, idle handle and its core with `handle_out`,
  `prompted`, `sent`, `thread_bound`, `turn_bound`, `acked`, nonempty bound IDs,
  `phase == .Stopped`, `sealed`, `done`, `pending == 0`,
  **`terminal == .Interrupted`**, `verdict == .Cancelled`, `reason == .Cancelled`,
  no rejection, unknown outcome, retryability or granted permission. Reject
  sink refusal, known transport/ownership failure and any tool or sender veto
  below. These are conjunctive checks. In particular `acked` is the turn/start
  reply. Neither `interrupt_sent` nor `interrupt_acked` establishes the terminal.
* `frames.odin` checks start replies, binds IDs, reclassifies queued frames and
  maps the terminal status and error. `wire.odin:scope_classify` requires both
  IDs. In `machine.odin:step_note` only a match in Active or Settling sets
  Interrupted. Foreign or missing scope cannot supply it, conflicting aliases
  fail, and later frames cannot replace the first stop. `Decide` computes
  unknown for multiple definitive outcomes. Interrupted itself sets `failed`,
  so requiring `!failed` would reject the witness. Cancelled can also win over
  Completed. Reject that combination here. Preserve the existing success path.
  The existing `driver.qnt` witnesses `cancel_interrupt_run` and
  `terminal_before_reply_run` explain why either reply ordering works.
  Even an error response to request 4 can set the ACK bit. An ACK alone,
  cancellation, rejection, EOF, deadline, process exit, kill, shutdown or
  `unknown == false` never supplies this receipt.

### Two independent vetoes

Require `!core.tool_seen` and no started, finished or failed ledger entries.
Conservatively refuse denials too (`core.denials` or ledger denied count).
The CLI fixture explicitly uses read-only access, which permits tool events.
A Locked-only predicate would miss it. **The present fields alone lose some
negative evidence.** In `frames.odin:map_note` tool items at a tool level
become Display, then `deliver` updates the ledger only for Emit.
`core_may_emit` is false in Settling. A matching command start after cancel
followed by Interrupted can therefore leave both existing tool flags clear.
Output-only tool notifications at tool levels can also be ignored.

Keep the positive fact entirely derived from the existing checked core.
Add one private, zero-initialized, monotone observation veto on the one-turn
Handle for tool evidence otherwise lost. Set it during matched decoding,
before the emission gate, in the existing tool-item branch and the recognized
command, file and MCP activity branches, including terminal interaction.
Apply the same path to retained frames. Cover a matching tool completion
without a start. Do not emit after sealing, manufacture ledger entries, change
`Core`, or change ordinary prompt results. The query only reads this veto.
If the veto cannot be provided, keep tool-capable turns ineligible until this
gap is closed. The guarantee concerns the trusted driver's protocol evidence,
not unreported behavior by a dishonest executable.

Require `!h.steer.uncertain`, no pending ordinal, no queued, partial or sent
write and a revoked binding. `steer_revoke` clears pending state, so checking
pending alone loses uncertainty. `prompt_turn` can return Transport with
unknown outcome even after core cancellation. Never override this error.
A wrong live steer ID or turn, malformed reply, partial write, possible send
without a valid result or timeout after send bars replacement. Ignored stale
IDs confer nothing. Retain the existing definite unsent/rejected distinction.

## Carry one private value through the worker

1. In `odin/adapter/codex_darwin.odin` add a watched entry returning the usual
   owned `Step_Outcome` and a separate zero-default typed observation by value.
   Share the existing authorization, options, backstop and single call to
   `run_step_core`. Only this entry constructs the real driver together with
   the private observation hook. It accepts no injected driver or core.
   Keep the normal entry and generic `run_step` unarmed. A Codex route,
   executable, steer callback, or matching prompt function alone cannot
   authorize a cast.
2. Pass an optional private typed hook through `run_step_core` and its local
   `Run` (default nil). Use a provider-independent private enum and a proc
   taking the inner handle and returning that enum. Only the Darwin bridge
   imports the concrete query. Bind the hook to the exact driver constructed
   there, check the original open, prompt, close and context pair before use,
   and arm only after that successful open. In `wrap_prompt` call once on
   `r.inner_handle` after `r.inner.prompt` returns Cancelled, known, attempt
   one, preserving existing deadline sampling and error precedence. Never
   pass the wrapper handle, driver context or event context. No hook for
   tests injecting a driver through generic paths, even with route Codex.
   Retain only a local candidate until the normal close and core return.
   Publish once explicitly before return. Leak cleanup confers no receipt.
3. Require one open, one prompt and one normal close, captured Miko facts,
   one attempt, host cancellation cause, primary and inner kind Cancelled,
   adapter reason Cancelled, turn ran, no completion, publication, tool,
   unknown, retry or cleanup failure. Require both Miko and adapter close
   kinds None, no primary or close uncertainty and cleanup Succeeded.
   Refuse deadline, event/output limit, permission, sink, allocation or
   contract failures. A spontaneous interrupted terminal alone cannot
   authorize a stall replacement. Leave every outcome bit and count intact.
4. Codex has nil driver `wait` (retry delay). Physical wait belongs to
   `close_session → teardown → process.shutdown`. Preserve its single checked
   waitpid, EINTR handling, group cleanup and bounded escalation. Lost status,
   release without reap, failed wait or overrun must fail the close gate.
   `h.reaped` alone also covers a failed release. Test actual consumed status
   (`reap_ok`) and close errors in Miko. Never wait again or infer success
   from an exit code. In `flowrun/dispatch_darwin.odin` also require successful
   watched private child directory removal before accepting the candidate.
5. Select the watched entry only inside the actual Codex grant branch for
   a controlled, non-standalone local agent with nonzero watch epoch, full
   hooks, start and evidence sinks, fresh child and matching live Start_Bind
   token. Include rerun even when no steer was requested. Recheck token and
   epoch after return. Store a private value on Job containing the positive
   class, captured token, epoch, full ticket and route. Clear it and stale
   epoch on every monitor reset, failed begin and pool reuse. No changes to
   Job_Scalars, `scalars_of`, `job_scalars`, `map_job`, `map_outcome`,
   `ALL_EVIDENCE`, verified output, clean refusal or retry advice.
6. The worker alone writes the value before `job_complete` releases done.
   Preserve the synchronous worker-stack binding through close, token checks
   on callbacks, mailbox mutex and stable session-owned slots through join.
   No new thread, shared pointer publication or asynchronous observer.
   Keep lifetime comments on borrows. The pump remains the sole pipe owner.
   Capture the expected token and envelope before join because
   `effect_pool_join` destroys the thread, zeros the token and clears used.
   A checked flowrun accessor reads the copy only after join, before reuse,
   requiring retired token, unused slot, acquired done, matching saved stamp,
   ticket, epoch, route, Cancelled status and consistent valid scalars.
   A ready poll is insufficient. Never recover identity from a recycled slot.

## Consume only in watch settlement

Keep `watch_settle`'s live `watch_slot_matches` check, final ordered poll and
stop arbitration. Validate the spent right, selected head and owner, complete
key including attempt, dispatch revision equal to slot generation and job
epoch, live token, ring and ingress stamp, selected lineage and grant.
Revalidate against the saved envelope after join. Require observed Start,
no evidence loss, no outstanding mailbox command or result, zero live nudge
and zero folded pending ordinal. Check selected Nudge_Result even if progress
already marked Answered. An Unknown latch survives mailbox clearing.
Never use the invalidated live binding as proof.

For a committed stall fence, require a successful per-job stop request
(record the result currently discarded by `watch_fence_slot`), job stop
source Job, matching Stopping attempt and no latch. Do not confuse the
pool's Draining-to-Forced cancellation signal with proof of a process exit.
Start with `mapped := rp.map_job(job.scalars)`. Only for this validated
interruption derive a **local** copy of `rp.job_scalars(job.scalars)` with
`terminal_receipt = true` and pass it through `rp.map_outcome`. Require
Cancelled and None_Outstanding. Use the latter for teardown and accounting
only. Do not change the original scalars or outcome. Never synthesize
Reconciled. Unfenced completion still uses the original mapping. Missing
proof leaves unknown effects and the existing denial, freeze and drain path.
Discard all fenced text, including a late success.

Use `watch_joined_cost` with that same effective mapping and verified false.
Keep `usage_capture`, `job_usage_copy` and `watch_job_usage_copy` unchanged.
An interrupted prompt publishes no final usage snapshot. With no snapshot,
not required and definite, `monitor_usage_decide` settles absent cost as
Unreported. Never copy a stream sample or invent reported zero. Unknown
effects stay Pending. Preserve required-report, ticket, route, canonical
cost and overflow checks. Pair Usage for the old key with Stop_Confirmed
in the same selected delta. Keep duplicate and conflict rules.

For `watch_frozen_account` allow the same checked receipt for **accounting
only** after a terminal stop, including pool cancellation. Require the saved
envelope against the frozen uncertain key and original dispatch, started
lineage, no unresolved delivery or uncertainty latch, joined checked facts
and clean teardown. Here the selected terminal replaces the stall fence and
per-job stop requirement. Use the same local scalars for both mapping and
suffix evidence. Preserve the terminal digest, cause, suffix chain and
one settlement per outstanding key. If arbitration freezes during stop
selection after the slot was cleared, retain the joined copy until selection
returns and use this suffix path only if the pair was superseded and the key
is still outstanding. No suffix can create a launch right.

## Successor review

The supplied handover and rerun share the teardown failure. I found no
second unconditional blocker for those two inputs in the source. Keep
these checks explicit in implementation and native regression coverage.

* `recovery.tick` chooses Handover after delivered unanswered grace with a
  live session. Rerun strategy or definitive delivery failure chooses Rerun.
  The saved plan survives binding revocation. Do not recompute it from the
  ended session. Preserve caps, timeout on a spent allowance, shared budget,
  attempt and revision bounds, grant and `replacement_allowed` in both live
  selection and fold. Commit only an applied safe Stop_Confirmed together
  with the charged Replace_Reserve before a successor. Preserve the old
  ticket and window occupancy, raise the attempt, reset sequence and session,
  and consume the reservation once with fresh Claim and Dispatch.
* Check step expiry explicitly after drain and before replacement selection.
  `watch_poll_slot` skips fenced slots, `stop_wins` checks scheduler priority,
  and `watch_confirm_stop` currently omits the expired fact. Host cancellation
  can mask a deadline during drain. Carry the old live expiry through final
  selection arbitration, reject equality and never grant a new step budget
  to evade expiry. Root cancel, clock loss, owner loss or deadline still win.
  Preserve definite accounting on a denied start. A stale or failed stop
  cannot supply new permission.
* `watch_dispatch` uses the authorized original operand. Handover renders
  bounded redacted v1 context and binds the previous assembly digest.
  Rerun retains the original input. The smaller-input rule applies to
  explicit overflow repair only. Verify full size, hash, input revision,
  parent and grant before start. Fresh epoch, private home, process, thread
  and turn are mandatory. No fallback, nested retry or replayed effect.
  A crash before selected confirmation leaves a dispatched ambiguity.
  Only an unconsumed safe reservation may rotate without a second debit.
  Keep existing journal, replay scalar and suffix formats.

## Native acceptance requested from the coordinator

* In Miko extend Codex boundary, integration, scripted fixture and external
  consumer coverage. Prove repeated observation is inert, unavailable for
  nil, pre-prompt and synchronous callbacks, and copied safely before close.
  Exercise real matching interrupted terminal before and after interrupt
  reply, ACK only, error ACK only, early cancel, rejected start, wrong
  thread/turn, conflicting aliases, malformed terminal, completed under
  cancel, failed status, EOF, timeout and kill. Inject tool start/end and
  output-only activity before and during settlement at read-only access,
  Locked violations, partial steer, crossed reply, lost wait and overrun.
  Assert unchanged ordinary events, verdict, no retry, exactly one close
  and actual reap or explicit failure.
* In Noko exercise generic fake Codex handles and foreign drivers with a
  trap observer that must never run. Cover ordinary jobs, nil hooks, stale
  token, sibling ticket, reused slot, wrong generation, pre-join read,
  missing close, close fault, home removal failure, no Start, timeout during
  drain, late callbacks, pending and superseded unknown sends. Assert the
  original cancelled scalars still map Unknown independently. Only the
  authenticated local projection settles. Check absent versus reported zero,
  malformed cost, pending, duplicate, conflict and frozen suffix reopen.
* Use the shipped local `noko workflow run` and the existing cut driver via
  `tests/attempt_watch/native.py` and `peer.py` with private scratch, store,
  HOME, configuration-sourced model and offline peer barriers. Keep all
  existing assertions. Nudge uses one process and one steer. Handover uses
  one matched steer, interruption, one debit for replacement and exactly
  two starts with fresh IDs and redacted context. Rerun uses no steer, one
  interruption and two starts with identical authorized input. Verify old
  exit and join before next start, only successor output, exact usage and
  charges through two status reopens and terminal resume. Keep static and
  window ordering, item 8 replacement, cancellation, takeover and tamper cases.
  Add ACK-only, mismatched terminal, tool during drain, wrong steer reply,
  expired deadline, exhausted budget, failed successor and cuts around join,
  selection and redispatch. Assert no unsafe extra start, no leaked private
  data and all children reaped. Fail bounded waits on timeout.

No implementation, dependency update, build, test or verification was run
for this design. Native evidence, safety and integration checks remain with
the coordinator. Preserve all independent gates and existing bounds.
