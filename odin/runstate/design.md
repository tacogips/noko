# Restartable local runs

Proposed for independent review. The safety property is that each logical flowrun
ticket can cross the effect boundary at most once across all committed prefixes,
including after coordinator loss. An effect may run zero times. Losing the answer
can cost the run. No local protocol can infer external success from an empty inbox.

## Invariants and assumptions

1. One permanently unique nonzero u64 run ID binds one immutable definition,
   execution policy and initial clock sample. Never recycle a deleted ID. The only
   writable head is the exact committed revision under exclusive ownership.
2. Every issued ticket has one current reservation or one immutable disposition.
   Every reservation consumes a fresh, strictly increasing run-wide attempt.
   Only a committed dispatch for that exact reservation can authorize one invocation.
   A reservation alone proves no invocation. No edge moves dispatched work back
   to reserved, even after expiry, loss of ownership or cancellation.
3. Running live tickets and active reservations correspond one to one. A response
   must match the entire dispatched key. Removing or replacing one key never
   grants its successor any rights over an earlier result.
4. Accepted success, output reference, route, scheduler settlement and any resulting
   join or final receipt commit together. At most one success per index and one
   ordered continuation per wave. No partial join.
5. The first terminal commit freezes all fields, including the reason and evidence
   of possible effects. Replay, status and drain cannot issue work or revise history.
   Rejection leaves every logical field and output buffer unchanged.

Assume a trusted coordinator, authenticated worker channels, immutable admitted
plan, stable storage with exclusive compare-and-commit and no rollback of committed
prefixes. A digest identifies bytes, it does not authenticate a worker. Exclusive
ownership must fence writes from a superseded handle even if the revision still
matches. No concurrent writer while authorizing a launch. An already authorized
worker may outlive its owner. No claim of process termination or external exactly-once
delivery. Store corruption, missing history and loss of ownership fail closed.

## Boundary and value contract

One package in odin/runstate with private helpers. Use base/core and ../flowcore,
the pure plan and scheduler split out of flowrun. Nothing below this package
reaches a process, HTTP, agent or adapter package. No CLI, process, provider,
storage, clock or allocator calls in transitions. Neither flowcore nor runstate
imports runstore or runhost. Runhost composes them. Use the public scheduler as
flowrun's run.odin does, never its self-driving run loop. The kernel owns no second queue, graph walker,
batch cursor or budget.

The following names specify roles and field semantics. Use fixed-width unsigned
integers, closed u8 enums, explicit presence flags and zero for absent fields.
No serialized pointers, enum ordinals inferred from a foreign schema, native
struct dumps, padding, borrowed strings or allocator state.

| Value | Required contents |
| --- | --- |
| Identity | run_id, SHA-256 of exact admitted definition bytes, SHA-256 of immutable execution policy including dialect/version and nonsecret launch constraints. Reject all-zero digests. Host verifies both on open and independently obtains fresh explicit authority. |
| Header | Identity, limit u32 in 1..256, start_ms u64, deadline_ms u64 in 1..86,399,000, stall_ms u64 in 0..86,399,000 (zero disables). Creation is revision 1. |
| Ticket | Lossless flowrun.Ticket with run_id u64 and serial, step, wave, item u32. Serial 1..limit, step zero-based below 128, ordinary wave=item=0, child wave positive and below serial, item below 8. Also require exact production issuance. |
| Key | Identity, Ticket, attempt u64. Attempt starts at 1. Revision is a separate u64, never part of a worker's equality test. |
| Ref | Positive u32 byte count and nonzero SHA-256 of exact bytes. Bound by 4096 for child or agent output and 196633 for forwarded ordinary text. |
| Active | Key, Reserved or Dispatched, reservation revision, dispatch revision and last progress ms when dispatched. |
| Receipt | Ticket, final attempt, closing revision, disposition, optional output Ref only for success, specific failure cause if applicable. |
| Terminal | Identity, revision, cause, optional decisive Key, used, highest attempt, optional sink Ref only for Succeeded and explicit uncertain keys (up to two). |
| Record | Identity, expected revision, successor revision, sampled now_ms, tagged accepted operation, exact affected keys and resulting evidence. Include derived issue ticket, replacement attempts, accepted result Ref and ordinary route where applicable, closed receipts and terminal decision. No ambient inputs during replay. |

The durable representation is Header and a contiguous sequence of Records. The
head caches header, revision, last accepted time, attempt high water (initially
zero), flowrun.Sched, at most two Active entries, eight indexed current wave
Refs and source step, current input Ref if present, receipts indexed by serial
minus one and optional Terminal. Prior superseded reservations remain evidenced
by their replacement records as unlaunched. Never index from untrusted fields.
Use the exact flowrun constants, including MAX_STEPS distinct from MAX_BUDGET.
Compare semantic fields including array lengths, inactive slots in runstate
values and optional presence. Ignore no extra data in decoded records.

### Public operations

* create(out, plan, header) initializes caller storage using sched_init with the
  admitted plan, run ID and limit. Validate header first. Store inserts only
  if absent. A failed create publishes nothing. Treat head internals as opaque.
* prepare(current, plan, expected identity and revision, sample, command, scratch)
  returns a Decision with status, proposed Record and candidate head in disjoint
  caller scratch. Sample carries now_ms and a trusted cancel flag. Commands are
  Reserve, Dispatch(key), Progress(key), Complete(key, outcome, borrowed bytes),
  Stop(reason), Poll and Recover. No supplied next step, attempt allocation,
  retry permission or selected route. Expose read-only status, active keys,
  receipt lookup by ticket, terminal and ordered input views. Expose the plan
  node kind and input for a reservation so host resources can be preflighted.
  A Decision is never authority to launch.
* The store contract is append(owner, identity, expected revision, record)
  returning Committed at the exact successor, Conflict, definitely NotWritten
  or Unknown. Store compares and persists the whole accepted change, including
  receipts, before acknowledgement. Publish by swapping candidate and current
  only on matching Committed. No speculative changes to current. Discard on
  conflict or definite failure. On uncertain write, lost ack or ownership loss,
  stop using that handle, signal and drain local jobs, reopen exclusively and
  reconstruct before proceeding. Never replay a side effect to resolve a write.
* apply_record(current, plan, record, supplied result bytes when needed, scratch)
  reconstructs the command and runs the same production decision, requiring an
  accepted change and equality of every derived field. No dispatch callback or
  permit. Fold from create to an independently expected head revision and identity.
  Reject gaps, duplicates, reorder, truncation relative to that head, surplus,
  unknown tags, malformed optionals, mismatched digests, impossible times,
  forged routes, live sets, attempts or receipts and any record after terminal.
  No partial reconstruction may become executable. Decoding, checksums, durable
  head selection and torn-tail policy belong to runstore.
* inspect/rebuild is pure and preserves even Dispatched exactly. Recover is a
  separate committed command mandatory on takeover before ordinary work, under
  the new exclusive handle. Terminal returns its existing receipt immediately.
  A status reader never takes over. Runstore can expose committed terminal
  metadata without hydrating text. Full executable reconstruction requires the
  verified plan and results. Status alone cannot authorize any transition.

## Transition and failure order

Operate on a valid head. Validate decoded structure before constructing typed
values. First reject wrong identity, then stale revision, then return Frozen
for terminal. Check command tag, required key, exact active phase and
sched_is_live before inspecting worker data or applying that worker's clock.
Return Invalid for malformed commands, Stale for absent or mismatched workers
and Idle for no change. None write a record. Trusted cancellation and ticks can
always be submitted independently of a rejected message. The coordinator
samples before each issue, dispatch and settlement and polls while waiting.

For eligible commands take the first applicable row. Persist the winning event,
never a losing payload. Normalize a sampled cancel to Stop(Cancel), expiry
or stall to Poll with the original sample, and missing time to ClockLost
with now set to last. Normalize Exhausted to an internal Stop(Exhausted)
valid only at revision 4095 after the first three guards. Replay checks that
capacity boundary, without needing the discarded proposal or any result bytes.
Likewise normalize invalid successful agent text to definitive Failed. Only
accepted agent success requires a result blob during replay.

| Priority | Decision |
| --- | --- |
| 1 | Sampled cancellation or explicit Cancel commits Cancelled immediately. |
| 2 | now below last accepted sample or flowrun.remaining_ms(start,now,deadline) unavailable commits Timeout. Keep last time at its high water on regression. |
| 3 | If enabled and now minus last progress is at least stall_ms for any dispatched key, commit Stalled citing the lowest expired serial. Only subtract after ordering checks. |
| 4 | Recover with any Dispatched commits Ambiguous. Otherwise apply the command below. |
| 5 | Reserve the final record for a terminal decision. If an otherwise changing nonterminal command would occupy it, discard that candidate and commit Exhausted against the original head instead. No dispatch. |

Only changes advance revision by exactly one and last time to max(last,now).
Use one restart-comparable trusted millisecond timeline including downtime.
A process-local monotonic epoch cannot be reused across boots. Host must
establish continuity or stop as Timeout on unavailable time (explicit trusted
ClockLost event at priority 2). Never renew a deadline. Before physical launch
recheck cancellation and remaining time, pass only a positive remainder.
A stop after the dispatch commit still leaves uncertainty. Poll without expiry
is Idle. Progress requires authenticated meaningful new output from the matching
dispatched attempt and a strictly later timestamp than its last progress.
Heartbeats, duplicate observations and silence do not reset stall. Host deduplicates
stream events and may coalesce progress, never advance it on unrelated work.

* **Reserve** calls sched_issue once on the candidate. On success allocate the
  next attempt and save Reserved atomically with the issued scheduler state.
  No launch. A false return with terminal Step_Limit is a real terminal commit.
  Other false returns are Idle. Flowrun funds the entire contiguous batch before
  opening it and charges each actual issue once, including local steps and joins.
* **Recover** with only reservations replaces all of them atomically in ascending
  serial order with fresh attempts. Preserve tickets, inputs, completed siblings,
  used, batch and join state. No new sched_issue, no refund. Empty live set is
  Idle. Old dispatch proposals fail CAS and old keys cannot settle. A host
  unable to start before Dispatch can stop Internal with unlaunched evidence or
  leave Reserved for takeover. No worker message can certify nonlaunch.
* **Dispatch** requires Reserved. Commit Dispatched, dispatch revision and progress
  baseline now. Only the coordinator that receives definite durable success for
  its own fresh Dispatch may invoke that descriptor once, synchronously handing
  it to one owned job under exclusive authority. Consume that right before the
  call. No launch from stored state, replay, polling, duplicate acknowledgement
  or successful reservation. Recheck the key is still active. Host obtains any
  required fresh grant before proposing dispatch. No credentials in state.
  Crash between commit and invocation is deliberately ambiguous.
* **Complete** requires Dispatched. A verified successful output settles via
  sched_settle_success. A definitive failure settles via sched_settle_fail
  with Failed, Internal, Out_Of_Memory, Cancelled or Timeout. A malformed
  successful agent result becomes Failed with no published bytes. Lost contact,
  uncertain launch or missing completion is a separate Lost outcome committing
  Ambiguous, never a definitive failure. A worker sends its original Key.
  Coordinator uses the current revision for a still-live reply after a sibling
  commits. A stale CAS never silently rebases. Revalidate before resubmission.
* **Stop** allows Cancel, ClockLost, Internal or Out_Of_Memory from the trusted
  coordinator. Stop and expiry use sched_stop, projecting Stalled to Timeout
  and Ambiguous or Exhausted to Internal while retaining the exact durable cause.
  Snapshot affected keys before flowrun clears live. A settled key gets its
  success or definitive failure receipt. Every other revoked Reserved gets
  Unlaunched and every unresolved Dispatched gets Uncertain, including the
  Lost key. Keep these independent of the primary stop reason. Clear active
  work and runnable input views. No failed run publishes final text. Signal
  peers and physically drain outside the kernel. A terminal commit racing a
  success wins only by CAS. On a joint observation cancellation wins before
  time checks and simultaneous completions are processed by increasing item.

Bound the journal at 4096 revisions including creation, with revision 4096
terminal only. Each change allocates at most two attempts. Thus high water
is at most twice revision minus two. Check capacity by subtraction before
incrementing either counter, reject impossible imported counters and never
partially replace a pair. Exhausted is a recorded resource failure, never an
implicit retry. Progress is optional evidence subject to this same finite
limit. Test the last slot with both a terminal and a nonterminal proposal.

## Data and ordered recovery

Use plan_node_kind on scheduler-issued steps. All operations follow the same
reservation protocol. Literal derives plan_literal, Pass forwards the exact
input, Fail yields failure, Agent alone accepts external successful text validated
by flowrun.text_valid. Do not accept supplied overrides for local results.
Ordinary input starts empty. Use plan_route on actual ordinary success bytes,
including equality branches. Local installs current text, Sink stores final
Ref, Fanout retains the source step and resets the wave slots. A child uses
plan_item(plan, source_step, item), never a node name or the wave serial as a
step index. Child settlement passes an empty Route. Save the indexed output
and capture wave size before settlement. Only a sched.joins increment publishes
the complete array as current input, once. The scheduler issues the ordinary
join ticket separately. Its budget may fail even after all children succeeded.

Match flowcore.join_array byte for byte. In input order quote each
UTF-8 string, escape quote and backslash with backslash, encode control bytes
as lowercase six-byte Unicode escapes, leave slash and other bytes unchanged,
separate with commas inside brackets with no spaces. Check capacity before
each append. Maximum 2 + 8 × (2 + 6 × 4096) + 7 = 196633 bytes. Repeated items
are distinct by index. No implicit sorting by completion or content.

Host stages immutable successful agent bytes in protected result storage under
the exact key and Ref before committing a reference. Retain through the replay
lifetime. The journal contains only metadata and digests. No prompts, raw
outputs, paths, grants or diagnostic strings. For replay supply one such blob
at a time, verify size, text and hash, and regenerate local and joined values.
Missing or changed material blocks execution without redispatch. An orphan
blob cannot stand in for a receipt. If staging fails after dispatch, stop with
uncertainty or leave the old dispatched head for recovery. A terminal receipt
survives loss of output availability. Never synthesize empty success.

Caller supplies two nonaliasing fixed workspaces, each with one head, one
196633-byte current/final buffer and eight 4096-byte slots. Use pointers,
explicit lengths and initialized storage. Budget at most 512 KiB per workspace
including metadata and 2 KiB per logical record in memory, checked by size tests.
Stream records, no history-sized allocation. Fixed hash scratch and bounded
loops over at most 256 receipts, eight items, two live jobs and bounded byte
buffers. No per-transition heap allocation, recursion or retained borrowed
data. Use lengths and checked conversions before slicing. Caller owns plan,
job input copies (at most two joined-size buffers), and persistence resources.
Copy borrowed completion data during prepare, release every outcome once even
on rejection. Views expire at workspace reuse. Pin or copy before handoff and
drain before release. On allocation failure before initialization publish
nothing, release earlier allocations in reverse order. After initialization
use preallocated space for terminal proposals. No IO failure counts as a commit.

## Reference decisions

The reference paths below are relative to .raven/reference.

* impl-plans/active/p4-session-store.md and crates/core/noko-session/src/claim.rs,
  store.rs and local_fanout.rs separate storage, exact expected snapshots,
  ordered reservations and immutable receipts. crates/core/noko-runner/src/runner/
  execution/claimed_launch.rs and local_fanout_settlement.rs motivate the atomic
  launch boundary and indexed publication. Keep the finite local flowrun dialect,
  including fail-fast waves, without nested sessions or a second policy engine.
* Sources/RielaCore/DeterministicWorkflowRunner+Recovery.swift checks identity
  and returns terminal output on resume. WorkflowRuntimePersistenceSnapshot.swift
  and SQLiteWorkflowRuntimePersistenceStore.swift separate reconstructible
  evidence from runtime handles. Here reruns require a new identity and explicit
  authorization. No reopening a failed run or budget reset.
* design-docs/specs/design-node-stall-recovery.md distinguishes progress from
  heartbeat. The local effect contract excludes automatic nudges, handover and
  rerun after dispatch. A stall freezes uncertainty even if a worker later exits.

## Review and verification obligations

1. Prove general Lean results for exact identity and attempt fencing, monotone
   nonwrapping revision and replacement, dispatch predecessor and uniqueness
   over histories, terminal absorption, cancellation and elapsed-time precedence,
   absence of automatic ambiguous retry, and indexed join completeness and
   permutation independence for distinct successful indices. State scheduler
   assumptions explicitly. Connect executable Lean decisions to native cases
   in check.py. Proof covers the stated mathematical functions, with compiler,
   binding, storage, clock and host behavior outside that theorem.
2. Independent model.qnt with init, step, safe and named _run witnesses.
   Record previous state, operation (initially init), all inputs and observables.
   Track issued and dispatched histories, terminal evidence and indexed results
   independently. Cover two identities, two siblings, replacement, stale and
   duplicate replies, both completion orders, failure, cancellation, timeout,
   stall, ambiguity and budget refusal. External replay/ drives production
   decisions from inputs only and compares initial and every subsequent field
   including refusals. Reject malformed and empty traces. Report finite bounds,
   seeds and coverage separately from proof. Retain and shrink divergences.
3. After **every** transition including rejection, rebuild into fresh storage
   from field-wise copies of header and accepted records, independently supplied
   plan and result bytes. Poison old memory. Compare all logical fields, exact
   active bytes, receipts, status and next decisions with uninterrupted execution.
   Exercise crash cuts before and after each commit, lost acknowledgement,
   failed staging, two writers proposing the same revision, stale handle,
   no launch on replay and replay followed by takeover. Count actual fake
   invocations by ticket. Include one reserved plus one dispatched sibling,
   two reserved replacements, one done plus one reserved, two dispatched,
   post-join pre-issue and frozen terminal. Reject malformed histories above.
4. External Odin consumer compiles real plans and compares against direct
   flowrun scheduler calls and independent byte goldens. Cover equality and
   fallback, reused node, distinct steps, consecutive waves, widths one and two,
   eight items, identical items, reverse completion, escaping and maximum join,
   invalid agent text, worker failure and stop races. Two-child example budgets
   2, 3 and 4 stop before children, before join and succeed respectively.
   Include 256 issues, step 127, wrong key fields individually, late progress,
   exact expiry, regression, maximal clock, disabled stall and journal cap.
5. Test poisoned borrows, zero hot-path allocations, failed plan/workspace/job
   allocations at each site in the consumer and balanced release. Run pristine,
   single semantic mutant and restored cases with exact mismatch oracles for
   fencing, launch uncertainty and join order. No build failure, timeout or
   unrelated error counts. Keep approved proofs fixed. Use the existing design
   and migration gates, both native modes, dependency inspection, Raven checks
   and full repository suite where permitted. Record commands, complete log
   paths and final exits. No live provider or network required by this package.
