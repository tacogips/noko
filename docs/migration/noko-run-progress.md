# R3-F1 durable turn progress

First design. Implementation requires explicit approval from read-only design review.
This contract covers runtime R3 and the local coordinator parts of RC3 through RC5.

## Entry and scope

Extend the existing persistent prefix only.

```text
noko workflow run --store ROOT --run-id ID --stall-seconds S --max-replacements N [existing run options] FILE
```

flowplan decide requires every option before FILE and rejects any token
after FILE. HELP_RUN keeps FILE last. Place the pair among the options,
once each, and keep FILE last. A monitored agent turn needs a grant, so
options such as --max-steps, --deadline-ms and --authorize-launch precede
FILE in every accepted form. Reject a pair after FILE with Usage as today.
Require canonical unsigned decimals,
positive S and N from zero through recovery.MAX_CAP. Resolve the request
layer with recovery.resolve_policy, monitoring enabled, check interval
min(S, 30) seconds and remaining D18 defaults. Reject overflow, invalid
policy and impossible time budgets before creation. Apply identical checks
to typed input. Begin with a single tool-free agent turn and a fixed grant.
Reject unsupported opt-in combinations including model switching, profiles
and parallel work before admission. Add no route or provider flags.

Without the pair keep current parsing, APIs, reports and storage bytes.
Keep standalone execution and binding versions 1 through 3 unchanged.
Resume takes fresh matching authority and reads policy from storage only.
Status remains observational. Preserve grant-free safety settlement and busy cancel.

## Owners and durable boundary

* Put parsing, binding and coordination in named runhost progress files.
  In execute_run replace both literal zero stall inputs only for opt-in.
  Stage an immutable versioned policy manifest before create. Bind its
  canonical recovery.policy_digest and original grant fingerprint under
  a new binding version. Commit that fingerprint, boot, limit, start,
  deadline and nonzero resolved stall_ms through the header identity.
  Check exact bytes, version, bounds and commitments on every open,
  including busy cancel. Missing, changed or mixed generations fail closed.
* Keep recovery as the only watchdog. Use init per original reservation,
  prepare with separate current and scratch engines, inspect for reporting
  and export and restore for bounded durable images. Add a small pure
  odin/runprogress package importing recovery, runstate and flowrun for
  evidence admission and effect authorization shared by runhost and replay.
  Keep IO, providers and runstore outside it. Never import recovery from
  runstate. Recovery already imports runstate.
* Runstate owns tickets, activation, time and root accounting. Runstore
  owns publication. Add a versioned monitored journal extension only.
  Bind each engine image by length and commitment in its owning record.
  Sync immutable image bytes before append. Include previous commitment,
  key, engine revisions, canonical request, sample, decision and charge
  delta in the validated chain. Rebuild from the selected head only.
  Replay transitions against reconstructed views and check image equality.
  Never select an orphan by filename or accept a valid older image as head.
  Preserve existing record limits and reserve settlement space.
* Commit each host change and its recovery change at one owner-token and
  expected-stamp check. Validate source, policy, current receipt lineage,
  scheduler and revision under ownership. Swap scratch only on success.
  Publish the host receipt before consuming a one-use effect. Failed append,
  unknown commit or failed acknowledgement authorizes no IO from that decision.
  Resolve through existing recovery and receipt repair. A duplicate returns
  history only. Changed intent under the same ID conflicts.

## Monitored activation contract

Legacy v1 runstate stays byte and proof compatible. A monitored run is a
separate versioned activation mode sealed in the header with the policy
digest. Legacy records never carry it. Runstate cannot import recovery.

1. Stall deferral. Add a runstate monitored flag, set only by a validated
   monitored activation record. Legacy decide_priority is unchanged and
   remains the only path when the flag is clear. When the flag is set,
   decide_priority skips the Stalled freeze. Stall handling moves to
   recovery.Tick in runprogress, which runs first under the arbitration
   in invariant 1. Cancellation, deadline, time loss and boot checks stay
   in runstate for both modes. rs.prepare, rs.apply_record, rs.rebuild,
   st.validate_append_transition and st.recover read the flag from the
   rebuilt view, never from the caller. A header with stall_ms nonzero and
   no monitored flag keeps the legacy freeze. A monitored flag with zero
   stall_ms is rejected on open.
2. Replacement edge. Add one new monitored record kind, Replace_Reserve.
   It is the only edge from a Dispatched entry to a Reserved entry. It
   keeps the logical ticket, sets attempt to old attempt plus one, retires
   the old key and clears dispatch for the new key. Runstate accepts it
   only when the flag is set, the old entry is Dispatched, the record
   names a committed recovery Stop_Confirmed digest with eligible next
   mode, and the new attempt is within the header attempt bound. It
   consumes no scheduler dispatch uniqueness slot, because the logical
   ticket keeps its single scheduler claim. Legacy v1 has no such edge.
   Runstate.lean stays intact. Add a separate monitored lemma set proving
   Replace_Reserve preserves ticket uniqueness, strictly raises attempt,
   and never applies in legacy mode.
3. Joint replay. st.validate_append_transition and st.rebuild replay each
   monitored record against the runstate view and the bound engine image
   together. They check the Stop_Confirmed digest in the image, the
   flag, the key lineage and image commitment before accepting
   Replace_Reserve. A record with a mismatched pair fails closed. Rebuild
   from the selected head must reproduce both states with equal digests.

## Effect seam in flowrun and runhost

Do not change the pool semantics for existing callers. Add the following
only for monitored jobs.

1. Per-job cancel. Add a job cancel token to flowrun Job beside the
   pool-wide signal_stop. effect_pool_request_stop stays the shutdown
   path and keeps its permanent flag. A new per-job stop cancels one
   attempt only. agent_job checks the job token and the pool flag. A
   successor job gets a fresh token and is not cancelled by the stop of
   attempt 1. The pool is never stopped to replace a worker. Stop first
   requests a bounded drain window, set by a recovery-derived constant
   under the stop timeout, then forces cancellation after it expires.
2. Outcome propagation. agent_job stops discarding adapter.Step_Outcome.
   Job keeps the scalar fields reason, stop, cleanup, unknown_outcome and
   turn_ran by value. Add a closed mapping in runprogress.
   * Provider overflow reason maps to Outcome Refused with Provider_Overflow.
   * cleanup complete, no unknown_outcome and a definitive terminal
     receipt covering the request map to Effects_State None_Outstanding.
   * turn_ran with no terminal receipt, unknown_outcome, partial write,
     lost or unreadable receipt, silence or kill map to Effects_State
     Unknown.
   * Any unmapped value maps to Unknown. The mapping is total.
   Non-monitored coordinator mapping of non-verified completion to Lost
   is unchanged.
3. Start event. Record Op.Start at the first driver callback proving the
   child process started and a request was accepted. The per-slot sink
   emits a typed Started envelope once, bound to generation, key and
   dispatch revision. Dispatch alone never records Start.

## Live invariants

1. Sample cancellation, clock and boot before each claim, issue, wake,
   handoff and settlement. Recheck immediately before effect consumption.
   Cancel wins, then time loss, regression or deadline equality, then
   unresolved issuance, then stall handling. Latch stops through drain.
   Keep the original deadline across waits and restart. Bound sleep by
   elapsed time and the next recovery wake. Reject delay at least equal
   to time left. Never use a later sample to clear a failed check.
2. Ordinary runstate.decide_priority freezes Stalled before Progress.
   Preserve that contract for old records. For a validated monitored
   activation only, route the stall decision through recovery.Tick before
   accepting due-time traffic. Keep cancellation and timeout checks on
   every transition. Journal grace and stopping without freezing the run
   prematurely. Never clear stall_ms, forge progress or use ordinary
   Recover to replace dispatched work. Use the same arbitration in replay
   and reopen, including the safety-only grant check.
3. Prepare Claim against the actual Reserved key. Commit claim and Dispatch
   together. Consume Launch once. Record Start from observed worker activation.
   Keep dispatch and observed start distinct. Use the engine start baseline
   for monitored ticks. A missing start cannot wait past the root deadline.
   Pass a bounded per-slot sink through flowrun dispatch where the adapter
   currently receives an empty sink. Only the coordinator writes state.
   Bind the callback to the owned worker generation, identity, complete
   ticket, attempt and dispatch revision. Require worker_slot in Dispatched,
   a started engine and exact next sequence. Reject stale or repeated
   envelopes before assigning any new sequence.
4. Accept nonempty validated TextDelta as Output. Carry only typed evidence
   across the queue. Ignore raw bytes, repeated snapshots, warnings, usage
   and heartbeats for progress. Coalesce liveness outside the receipt log.
   Only applied Progress advances both progress clocks in one commit.
   Equal-time evidence cannot extend time. Drain bounded batches so floods
   cannot starve ticks. Overflow or lost evidence stops admission safely.
5. Persist every committed prepare result including denials and latches.
   Charge and commit a nudge ordinal before sending. Persist Nudge_Result
   before escalation. Unknown delivery blocks replacement. Only a bound
   live conversational session can receive a nudge. One-shot drivers expose
   no such session and take recovery's rerun branch. Never simulate delivery.
6. Commit Stop_Attempt before signalling. Fence late output and success.
   Retain resources through exit, physical join and generation retirement.
   Require independent evidence of no outstanding effects or reconciliation
   for that key. For a tool-free local computation allow a bounded drain
   to collect a definitive protocol terminal receipt covering the whole
   request before forced cancellation. Record settlement evidence only.
   Never publish its fenced result. Exit, kill, silence, partial write or
   an unreadable receipt alone leaves issued work unknown. Block retries,
   substitution and continuation across reopen. Never assume a lost worker joined.
7. Persist Stop_Confirmed and teardown evidence before reserving a successor.
   Require an eligible engine next mode and no latch. Keep the logical
   ticket and issue a strictly higher attempt under the current owner.
   Recheck before Claim. Use Claim for automatic rerun or handover.
   Reserve Retry for explicitly authorized changed input. Bind fresh grant
   and charge references to request, route, key, input revision and head.
   Count initial scheduler use once. Add one durable root unit per nudge
   or additional launch including handover. Check total against header.limit
   before every debit. Enforce engine allowance, attempt and receipt bounds
   independently. Never refund or wrap. No nested retry loop.
8. Recheck assembled redacted input size before launch. Keep local overflow,
   provider refusal, step limit, stall and uncertainty distinct. Never retry
   unchanged overflow. Keep prior attempts and charges visible. Resume
   cannot increase a limit. Complete the scheduler once from the unfenced
   winner only. No effect follows terminal reopen.

Session owns preallocated engines, image buffers and queue through join.
Borrow event text only during callback. Copy retained scalar values.
Wipe and free backing once with the supplying allocator on all exits.
Keep prompt, response, credentials and raw events out of watchdog storage,
reports and logs. Preserve existing source and result storage rules.

## Durable storage boundary (implemented first)

This stage adds the versioned storage and activation only. The runstate
monitored flag, Replace_Reserve, the flowrun start sink, the live watchdog,
proofs and mutation gates are still open. Until the runstate flag exists a
monitored header keeps the legacy Stalled freeze, which is safe and ends the
run. No recovery decision other than engine initialization is recorded yet.

* `odin/runstore/monitor.odin` is pure. It owns the sealed manifest
  (`NOKOMON1`, 268 bytes), the evidence entry (`NOKOEVD1`, 332 bytes) and the
  chain. The API is `monitor_manifest`, `monitor_valid`, `monitor_encode`,
  `monitor_decode`, `evidence_encode`, `evidence_decode`, `record_digest`,
  `chain_start`, `chain_check`, `chain_accept`, `chain_admits` and
  `chain_finish`. It never imports recovery.
* The manifest seals nonzero check, stall and grace windows, the header
  commitment, the recovery policy digest, the grant fingerprint, the
  replacement and attempt bounds, the root limit and a revision bound of
  `MONITOR_MAX_REVISION` (512). Each entry binds one engine image by size and
  commitment, the previous commitment, the owning key, engine revisions and
  head, the request commitment, the sample, the decision code and the charge.
* `odin/runhost/progress_binding.odin` holds binding version 4 (`NOKOHST4`),
  `progress_commitment`, `progress_seal`, `progress_request_valid` and the
  `Progress_State` owner. `decode_binding` accepts version 4. Versions 1
  through 3 are unchanged.
* `odin/runhost/progress_store_darwin.odin` holds `progress_stage`,
  `progress_arm`, `progress_open`, `progress_verify`, `progress_load_chain`,
  `progress_restore_head`, `progress_publish`, `progress_pre_append` and
  `progress_post_append`. Files live in the host directory as `monitor`,
  `i-<image commitment>` and `e-<revision><journal digest>`.
* Order per record is image sync, entry sync, journal append, chain accept.
  An entry is named by the journal digest that `st.record_digest` predicts, so
  reopen selects entries only through the committed history. An orphan stays
  unselected, an identical retry reuses the files and changed bytes under a
  used name fail as a replacement.
* `execute_run` replaces both literal zero stall inputs only for opt-in and
  stages the manifest before source, binding and journal. `execute_reopen` and
  busy cancel call `progress_open` and `progress_verify`. Resume compares the
  fresh grant with the sealed grant. `do_append` and the recover step publish
  and accept evidence for every committed record.
* Next stage attaches each recovery decision to its owning record through
  `progress_publish` with the real request commitment, charge and exported
  image, reserves `rc.SETTLE_RESERVE` revisions with `chain_admits`, and adds
  the runstate flag and Replace_Reserve.

## Replace_Reserve storage and activation (implemented second)

* `rs.Header` gains `monitored`. It is part of the sealed header bytes: header
  version 2 means monitored and version 1 stays byte identical. `header_valid`
  rejects a monitored header with zero `stall_ms`. `decide_priority` skips the
  Stalled freeze only when `h.monitored`. The host does not set the flag yet,
  so every existing run keeps the legacy freeze until the live driver lands.
* `rs.Operation.Replace_Reserve` (wire tag 12; the isolated tag 7 was never
  published, legacy tags 0 to 9 are unchanged with 7 Park, 8 Answer_True and
  9 Answer_False, and 10 and 11 stay reserved and are rejected by strict
  decoding) is admitted only on a monitored
  header. The event key names the old Dispatched attempt. The record issues one
  fresh key of the same ticket with attempt `highest_attempt + 1`, which is
  strictly higher and equals old plus one for the single-turn start. Cancel and
  time loss dominate. It keeps the single scheduler claim, never replaces a
  ticket with a receipt, and stops at `limit + MAX_REPLACEMENTS` attempts.
  `image.odin` checks the record shape in every selected image.
* The recovery Stop_Confirmed digest is not stored in the fixed record body.
  The owning evidence entry binds it through the request commitment and the
  image. `chain_check_replace` and `chain_accept_replace` check the record and
  entry together: decision `DECISION_REPLACE`, fresh key, one root charge, one
  engine step, an attempt above every seen attempt, the sealed cap and the
  `rc.SETTLE_RESERVE` revisions. `chain_check` and `chain_accept` refuse a
  replacement entry, so a host-only entry can never own a replacement.
* Host seam. `progress_publish_replace(s, e, image, record)` publishes under
  the joint check, `progress_post_append` accepts through it and reopen replays
  each journal replacement through `Progress_Ctx`. `progress_pre_append`
  refuses a Replace_Reserve record with `.Unsupported`.
* The recovery image codec keeps shared header fields only, so image restore
  compares the header with `monitored` cleared.

Still open for the live driver. Build the Stop_Confirmed request, reserve the
successor in the engine and export its image, fill the evidence request
commitment, set `monitored` in `execute_run`, and prove eligibility from the
image in `runprogress` before calling `progress_publish_replace`. The Lean
predicate theorem, Quint model rows and mutation gates are still open.

## Live coordinator and CLI wiring (implemented third)

* `execute_run` sets `Header.monitored` for the opt-in only and refuses a plan
  that is not exactly one agent step without fanout, worker or join roles
  (`progress_plan_ok`, code `unsupported`) before anything durable exists. Open
  and busy cancel require that binding version 4 and the header mode agree.
* The engine starts at the Reserve of the agent ticket, never at the literal
  entry. Each engine decision rides on one runstate record through
  `Attach`. `progress_pre_append` publishes its image and entry under the real
  request commitment, charge and `engine_head`, and a record that differs from
  the prepared one (cancel, expiry, clock loss) leaves the engine unchanged.
* `odin/runhost/progress_drive_darwin.odin` holds the live bridge. Claim rides
  on Dispatch, Start (first accepted driver event through the per-slot sink),
  coalesced Output Progress, Tick and Stop_Confirmed ride on a runstate
  Progress record, and Complete rides on the settlement record. A stall commits
  Stop_Attempt, stops that one job with a bounded drain, joins it, maps its
  `Job_Scalars` through `runprogress.map_job` and sends Stop_Confirmed. The
  replacement predicate then gates `Replace_Reserve` through
  `progress_publish_replace`. The successor is claimed, dispatched and started
  in the same pool with a fresh token. A fenced result is never published.
* `odin/runhost/progress_live.odin` holds the bounded single-producer ring,
  the one-shot started token and the sinks. Flowrun gains `Evidence_Sink`,
  `Event_Class` and `effect_pool_begin_evidence`, and dispatch passes a typed
  event sink only when a job has one.
* Root accounting is `scheduler.used` plus the replacement charges in the chain.
  A denied stop, a spent allowance, a latch or no room ends the run as a
  definite timeout. Unknown effects end it as lost, which freezes ambiguous.
* A progress record is committed at most once per check interval and only when
  output was admitted, so the sealed 512 revisions bound the run. When only the
  settlement reserve remains, admission closes and a stall replaces or ends.

First unsupported step: nudge. A one-shot driver has no bound live session, so
the rerun branch is the only escalation and `Nudge_Result` is never produced.
Handover is refused by eligibility. The live stall and replacement run against a
real synthetic provider process, exact crash cuts, and the proof and replay lane
are still open.

## Process acceptance cases (implemented fourth)

`tests/run_progress/check.py` drives the real debug and `-o:speed` CLIs, plus
the fixture driver build, against `tests/run_progress/provider.py`. The
provider is a synthetic local Claude stream peer scripted per launch. It counts
launches, the one side effect, its own exit time and pid liveness independently
of Noko, so launches, effects, exits and physical joins are never read from
Noko reports. `verify:run-progress` builds both modes and runs it, and `test`
includes that task. No production code carries a synthetic response.

Covered. Bad flags before any write, pair after FILE as Usage, unsupported
plan shapes, bad grant, a legacy run with no monitor files, a heartbeat flood
at zero allowance with and without a terminal receipt, steady output past the
stall window with monotonic status samples, one replacement then success with
exactly two launches and one effect, stall again at cap one, root limit one,
reopen and resume adding no launch, unknown outcomes (silence, kill, partial
write, no receipt) with no retry after the stall time, provider overflow once,
interrupt and busy cancel, cancel between stop and successor, deadline
equality, clock regression and boot loss through the driver, a crash after
dispatch with a mismatched and a matching resume, tampered and missing policy
bytes on status, resume and cancel, one request per launch with unchanged
input, and canary scans of monitor storage and reports.

Still unsupported, named in the script output and not claimed.

* Local input overflow. The assembled limit is a private adapter constant that
  no CLI sized plan reaches.
* Stale generation, ticket, attempt and sequence on a live successor. A
  stopped provider is joined first, so no real process can emit one. The
  injected cases stay in the native runhost tests.
* Bound nudge and handover. A one-shot provider has no live session.
* A legacy stall freeze on an old store. No CLI form can create it.
* Transfer between a queued tick and append, left to the native suites.

The expectations were written from the contract and this step ran nothing. The
coordinator run is the first evidence, and any mismatch is a finding, not a
reason to relax a case.

Crash cuts around publication, sync, append, receipt, confirmation and
successor claim, and a clock change at sleep expiry, have executable cases in
[tests/progress_cuts](../../tests/progress_cuts/check.py). See
[progress across owner loss](noko-progress-restart-cuts.md) for their status.

## Quint model and production replay (implemented fifth)

The expectations were written from the contract and this step ran nothing. The
coordinator run of `verify:run-progress` is the first evidence.

* `odin/runprogress/model.qnt` models one monitored agent ticket with a one
  shot provider. Actions are activation (`reserve`, `claim`, `start`), evidence
  (`beat`, `out`, `snap`, `ev_stale_gen`, `ev_stale_key`, `ev_dup_seq`,
  `ev_inactive`), `tick`, charge (`claim` of a successor), stop (`confirm`,
  `dup_confirm`, `late`), `try_replace`, `transfer`, `stale_tick`, `reopen`,
  `poll`, `cancel`, `expire` and `complete_ok`. Each row records the operation
  and inputs from init and the full observable state, including keys, both
  clocks, both revisions, receipts, budgets, cause, phases and effects. There
  is no nudge action, `nudges` stays zero, and a stall takes the rerun branch.
* Directed runs (`*_run`) give a witness for a valid replacement, an
  unconfirmed stop, root limit one, cap one, cancel after confirmation, cancel
  between replacement and claim, the deadline, deadline equality, a stop that
  is never acknowledged, unsafe teardown, heartbeat flood, output before the
  threshold, stale evidence after a transfer, reopen in every phase and a
  duplicate stop confirmation after the successor starts.
* `odin/runprogress/replay` is an external consumer. It calls production
  `runstate.prepare`, `recovery.prepare`, `runprogress.admit`,
  `runprogress.replacement_allowed`, `runprogress.map_job`, `runstate.rebuild`
  and the recovery image export and restore. It derives the replacement facts,
  the evidence binding and the recovery view from its own actual state and never
  seeds state from expected output. A reopen replaces the live head with the
  rebuilt one.
* `odin/runprogress/check.py` runs the Lean audit, the package tests, the old
  controls, `quint check`, the directed and seeded Quint runs, replay in debug
  and `-o:speed`, six compiling mutants from
  `tests/run_progress/replay_controls.json` and the dependency boundaries. A
  mutant must build, fail its named trace at its named step and operation, and
  show the required field divergences and no others.

Entry points are `mise run verify:run-progress` (which also runs the real CLI
cases) and `python -B odin/runprogress/check.py` under `.raven/raven builds run`.
Not covered by replay. The durable monitor chain and crash cuts inside
`progress_publish`, a conversational nudge, handover and local overflow stay in
the native suites or are unsupported as listed above. Transfer is modeled as a
generation change and a stale queued tick, not as a store ownership move.

## Acceptance evidence required

Run real debug and `-o:speed` CLI binaries with local synthetic provider
processes through the existing adapter. Count independent child-start,
request and effect records by attempt. Check journal and reported state
after a fresh process opens it. Use controlled barriers and bounded waits.
Use the separate fixture driver for exact crash cuts and clock injection.

| Case | Required observation |
| --- | --- |
| Invalid pair, bad grant, corrupt policy, local overflow | Zero launches. Provider overflow launches once and never repeats unchanged. |
| Heartbeat flood with zero allowance | One launch. Stall at threshold. No progress or refund. |
| Output before threshold across several intervals | One launch and one completion beyond the original stall window. |
| Wrong generation, ticket, attempt, sequence or late success | No reset or publication. Inject old events while the successor runs. |
| Confirmed safe stall then success with one replacement | Exactly two real launches, one accepted output and one cursor advance. Duplicate claim and reopen add none. |
| Stall again or exhaust root first | Two launches at cap one, one at root limit one. Reopen preserves depletion. |
| Cancel after confirmation or before consuming successor launch | One launch total. Reopen cannot run queued work. Repeat at deadline equality, sleep expiry and boot loss. |
| Partial request, lost receipt, crash after dispatch or unknown nudge | No additional launch or duplicate effect. Keep uncertainty visible even after stall time. |
| Transfer between queued tick and append | Old owner and stale stamp lose. Only selected history survives. Cut before and after image sync, append, receipt, stop confirmation and successor claim. |

Also check the documented CLI form with a grant and run options before
FILE, a pair after FILE rejected, a replacement running in the same pool
after attempt 1 is stopped, each Step_Outcome mapping row, legacy stall
freeze unchanged for old records and Replace_Reserve rejected in legacy mode.
Also exercise bound nudge claim, delivery, failure, grace and unknown
through production decisions and durable reopen. Test failed handover,
duplicate receipts, tampered images, mismatched resume and legacy stores.
Scan diagnostics and new records for synthetic canaries. Check allocation
failure at each owner, cancellation cleanup, leaks and double release.

## Proof and integration gates

Keep Recovery.lean and existing runstate proofs intact. Add a runnable
Lean theorem over the production replacement predicate. For every accepted
successor prove a prior committed matching safe stop, fresh attempt, no
cancel or expiry, and both post-charge counts within bounds. Derive these
from the decision equations. Check with pinned Lean without admits or new
axioms. This covers the predicate only. IO and evidence provenance need tests.

Model bounded activation, evidence, tick, charge, stop, transfer and reopen
in Quint. Record operation and inputs from init onward. Require deterministic
witnesses for each race and both allowed and blocked replacement. Replay
from an external Odin consumer through production admission, recovery.prepare
and journal decisions. Compare keys, clocks, revisions, phases, receipts,
budgets, cause and effects at every step. Never seed actual state from
expected outputs. Require specific mismatches for heartbeat reset, stale
acceptance, missing stop, ignored cancel, budget bypass and duplicate launch
mutants. Build failures do not count. Check public imports and forbidden
transitive dependencies with the package helper and external consumer.

Add `verify:run-progress` in mise.toml and include it in `test`. Require
all above checks with pinned tools. Fail on missing prerequisites or
incomplete logs. Separate build, proof and trace outputs under lane-specific
`.raven` paths. Keep minimized replay regressions under tests. Resolve
`root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use
`mktemp -d "$root/run.XXXXXXXX"` for private scratch, TMPDIR, TMP and TEMP.
Isolate HOME, data and process fixtures there. Clean only that run.
No live services, network, user data, interactive UI or real secrets.

The verification node records complete log paths and final exits for

```sh
git diff --check HEAD
mise run --jobs 1 verify:run-progress ::: verify:recovery ::: test:runstate ::: test:runstore ::: test:runhost
```

The coordinator runs `mise run test` after integration. Review, implementation,
proof, scoped verification and independent final review remain open.
Coordinate shared journal codecs, flowrun sink plumbing and mise aggregation
before merging. Conversational transport, explicit input repair, remote
reconciliation and scheduler transfer beyond local ownership remain separate
dependencies. No dependency pins or unrelated routes change here.
