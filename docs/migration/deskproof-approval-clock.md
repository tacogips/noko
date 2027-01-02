# Darwin approval clock across one launcher session

## Invariant and scope for review

For one physical approval, every accepted authorization sample is positive,
strictly before the same deadline, within 600000000000 ns of it and at
least the preceding accepted sample. Equality is valid. In order these
are ticket, installer snapshot, grant, pre-send, positive reply and first
enactment. Only the exact reviewed authority under both leases can reach
that last cut. At most one nonce attempt, no effect without a positive
reply and an independently live final sample, no second spend to continue.
A refused probe changes nothing. A failed authorization ends the operation
and cannot rewind the accepted sample, undo a spend or erase uncertainty.

This is a proposed implementation of [approval.qnt](../../tests/deskproof/approval.qnt)
`ticketLive`, `acceptedClock`, `safe` and the guards from `physicalInit`
through `validateWire/acquire/sampleGrant/consume/response/effect`.
The guards supply ordering beyond what the state predicate alone asserts.
Keep `init` separately. Preserve [deskproof](deskproof.md),
[repair](deskproof-repair.md) and [private seams](deskproof-private-seams.md)
in full, including the historical red evidence. This review concerns only
the reserved production clock gap and its native controls.

**No separate formal change is needed for these six checks.** Physical
snapshot, grant, pre-attempt, reply and post-reply regression runs,
expiry after reply, competition, invalid wire and read-only completion
already distinguish the required behavior. Use the existing guarded
comparisons without a new exact algorithm. This gives no proof of native
sampling, callback placement or file identity. Keep independent design
approval and coordinator acceptance of the current formal inputs before
dependent code. A different spend point, outcome contract, new observable
phase, renewable grant, changed continuation or new time calculation
would require separate review and applicable Quint amendment or Lean
theorem first. Leave an unrepresentable row open, including any request
to equate arbitrary raw ITF times with a live kernel history.

## Ownership and compatibility

One production editor owns both files below as one change. Serialize with
custody and refreeze downstream consumers. No changes to other production
files, imports, platform support, wire, grant, policy, durable data or tools.

* `odin/cmd/noko-desktop-delivery/launcher_darwin.odin` owns ticket time,
  session comparisons, installer observation and existing channel spend.
* `odin/desktopdelivery/local/install_darwin.odin` owns local comparisons,
  the synchronous adapter addition and the single first-enactment check.

Append one optional named field to `Install_Adapter`, a synchronous veto
taking existing `user`, a closed cut (snapshot, grant, first enactment),
the unchanged grant by value and the actual local u64 sample, returning
bool. Reject invalid cuts. Nil retains mandatory local checks. The command
always binds the real veto in `open_session` and `consume_install` requires
evidence of the grant cut in this session. Never select a fallback on
refusal. The callback has no output time, replacement authority or ability
to override local failure. No clock provider, mutable global, environment
switch, test branch, additional grant, separate policy or second apply.
Keep `installer_bind`, `install_preview`, `apply`, all existing callback
signatures and required-field checks. All in-tree initializers are keyed.
Appending changes struct size and would affect exhaustive positional
literals or binary consumers. Recompile every importer. No such positional
use or foreign layout contract was found here. If required outside this
source boundary, stop for compatibility review before changing layout.

`root_darwin.odin` stores the copied adapter in Root. Its user remains the
original stable Session or fixture pointer through root close. In particular
`installer_darwin.odin:inspect_installed` casts it directly to Session.
Do not wrap or replace that pointer, copy an owning Root, retain a run
pointer, intercept `created`, or change the data received by any callback.
Borrow synchronously under existing locks. Use private fixed scalar storage
only, no heap, worker, extra file owner or new foreign binding.

Direct importer inventory (file stems below omit `.odin`):

| Directory | Files and role |
| --- | --- |
| odin/cmd/noko-desktop-delivery | launcher_darwin binds, main_darwin opens, dispatches and closes, installer_darwin supplies policy, inspection and source, files_darwin supplies file helpers |
| tests/desktop_delivery/build_stage | main_darwin uses workspace delivery without an installer binding |
| tests/desktop_delivery/install | install_darwin_test binds fixture_consume, dd.decide and created, metadata_darwin_test shares local APIs |
| tests/deskproof/replay/approval | fixture_darwin binds fixture_decide and fixture_consume with attempt/probe/refusal and staged-source variants, replay_darwin and approval_darwin_test exercise calls, command_cut_darwin prepares the cut |
| tests/deskproof/replay/custody | native_darwin binds dd.decide, consume and created, custody_darwin_test, installed_darwin, inventory_darwin, record_fixture_darwin, replay_darwin and stage_darwin use local operations |
| tests/deskproof/replay/install | native_darwin_test binds dd.decide and fixture_consume |

Also retain the same-package staged binding in
`tests/deskproof/private/desktopdelivery/local/custody_darwin_test.odin`
with custody_consume. Existing non-launcher adapters have no wire session.
Desktop install, install replay and both custody fixtures use `max(u64)`
deadlines. Keep their positive, unexpired local contract and add local
ordering. The ten-minute limit belongs to the launcher ticket and is
rechecked there for every forwarded sample. Never impose a ticket issuance
window on standalone grants or exempt a maximal deadline from local checks.
Approval's live_deadline is fixture setup only.

## Sample path and refusal order

Read `clock_gettime_nsec_np(4)` (Darwin CLOCK_MONOTONIC_RAW, u64 ns)
at each production cut. Factor private pure predicates for supplied scalar
comparisons only. Reject zero, regression or sample >= deadline before
subtracting deadline minus sample for the ticket window. Never add a
window to a sample, clamp, convert units, sort or resample to pass.
Zero prior denotes initialization only. Keep the accepted ticket sample
separate from wire data and grant equality. Retain the accepted values
in named session scalars so the predecessor at each cut is unambiguous
even on equal ticks. Publish a cut only on success. Missing predecessor,
duplicate or out-of-order authorization fails closed. No reuse across
invocations. Keep local prior in Install_Run outside the Snapshot that
observe_install rebuilds.

1. **Ticket.** The foreground offline_launcher.py sets its own raw deadline
   and checks serial, challenge and expiry independently before accepting.
   In read_ticket keep peer PID/parent, uid, SO_NOSIGPIPE, exact 474-byte
   NOKODLV1 decode, widths, mode and flag checks, nonzero caller/run and
   ordered args_digest with trailing NUL per argument. Return the actual
   successful sample alongside the private decoded result to open_session
   (empty on error). Seed the fresh Session once, without a second read.
   Preserve descriptor protection and layout 3..8, private environment,
   run/workspace/install pins, names, metadata binding and lease checks.
   The transfer start and poll readings serve only the independent five
   second timeout with existing regression, short IO and EINTR handling.
2. **Snapshot.** main dispatch retains staged inspection before Install,
   nil-grant Status and preview paths and reviewed apply. Under install_run's
   independent flock and adapter.acquire, install_locked loads and observes
   the record, fills caller/run/custody and samples install_clock(4) once
   into snapshot.now. Preserve zero's existing IO failure and the current
   profile, identity and policy checks. On a grant-bearing first Allow,
   including read-only Complete, validate that very sample locally and
   forward it before grant validation. Keep prior policy denials and their
   precedence. The launcher requires acquired custody, the same grant and
   ticket deadline and compares against ticket time. A denied acquire never
   advances accepted time. Nil-grant reads have no approval chain.
3. **Grant.** Both existing install_grant_matches branches retain one fresh
   local read. Factor value checks from sampling. Require positive, live
   and >= snapshot, verified, nonzero nonce, caller/run against adapter,
   root against state, verb, expected sequence and source, exact desired,
   transaction nonzero and equal to step (also request for Recover), review.
   Forward that same successful sample against the session snapshot.
   Recheck snapshot identity after callback boundaries before relying on
   observations, including before consume or returning Complete. Keep the
   receipt/review/checked successor and recovery resolution tests. Complete
   without prior consumption ends here with zero attempts. Its extra native
   grant check refines the read-only acquisition, with no synthetic Lease
   or sampleGrant row. Recover binds desired to request.expect.current.
   install_decide normalizes only its policy copy. Never repair a supplied
   grant, accept an empty replacement for occupied A or infer caller
   equality from the nonzero wire check.
4. **Attempt.** consume_install still requires acquired and exact whole
   grant equality. In shared consume retain nonzero nonce, unspent,
   cancellation and session_current checks. Check a fresh clock_ns(4)
   against accepted grant time immediately before committing the attempt.
   Set accepted send time and s.consumed before the first transfer, even
   if no byte gets through. No retry or reset. Workspace Build and Stage
   reach consume_workspace through local build/stage and io_darwin under
   workspace authority. Keep exact request, verb and workspace root.
   Their direct predecessor is ticket time, then send and reply only.
   Inspect and Package do not spend. Never infer a workspace path from
   absent installer samples.
5. **Reply.** Only a complete byte 1 permits a fresh clock_ns(4) comparison
   against send time and current session validation. Record successful
   reply only then. Negative, lost, malformed, late or regressing reply
   aborts spent. A repeated consume refuses before transfer. Preserve the
   distinction between launcher attempt and installer's successful consume.
6. **First enactment.** In the loop retain a local first flag from
   `!consumed` before the consume branch. After success set consumed,
   run.attempted, owned_transaction, transaction_hint and exact Recover
   start as today. Keep transaction identity and uncertainty bookkeeping.
   Immediately before the first call to enact_install, on this iteration
   only, take a new install_clock(4). Require local liveness and >= grant
   time and the launcher veto against the positive reply. Require unchanged
   authority, acquired, spent and current session. No more consume, policy
   call, wait, or unrelated work before enact_install. Keep its leading
   install_snapshot_current after the callback and before any mutation.
   This protects Write_Intent and every possible first recovery action,
   including inverse move/swap, cleanup and Clear_Intent. A callback that
   substitutes a name cannot authorize the new object. This is an admission
   check at enactment, with no promise of atomic time and filesystem IO.

On subsequent iterations retain the latest local accepted sample as floor
(including first enactment), check fresh positive nonregressing snapshot
times and keep every existing deadline decision in dd.decide, including
continue_operation and recover_operation. Preserve cancellation, identity,
active transaction, recovery start, schedule and final Complete semantics.
Never rerun initial grant admission, require a fresh reply or reopen the
lease. Keep 64 iterations. An observer may only reject. Check local
conditions first and advance the local floor only after any required veto
accepts. A pure rejected regressedClock probe cannot alter a field.

## Exact outcomes through the wrapper

Return the original step and use install_fail on the live run for a new
authorization veto (Authority, Unauthorized). Preserve earlier errors,
including Identity on changed observations. No fabricated empty Outcome.
Keep these distinctions through install_run, apply, dispatch and report.

| Cut | Required evidence |
| --- | --- |
| Invalid ticket or failed pre-send check | No transfer or spend. Wire failure precedes acquire. Under custody retain the current state, journal transaction and occupied slots. |
| Callback returns error, including refused or lost reply | Preserve callback error and Unauthorized, spent if transfer was attempted, no enactment. Existing clean refusal returns Unchanged with zero transaction, outstanding journal requires Recovery_Required. Never promote a callback entry to successful consumption. |
| Successful consume followed by veto | One spent nonce, Authority, Unauthorized, publication Recovery_Required even on clean media, journal transaction or transaction_hint, exact record.state and remaining occupied plus already uncertain slots. No durable change or rollback. |
| Allowed work or read-only completion | Preserve actual transaction, remaining set, receipt and resolution. Complete is Committed only on matching nonzero receipt transaction, otherwise Unchanged. No second consume. |

Hold the parent's outer lease independently. Keep fresh description identity
and nonblocking flock, acquire once, release exactly once after success
even on veto, then existing success-only final snapshot validation, control
and run fd closes. First cleanup error wins independently, installer cleanup
failure forces Recovery_Required. Preserve main's with_cleanup order for
Root, workspace, run owner and inherited descriptors with channel last,
including partial open and Build descriptors. Preserve the original result
fields through each wrapper, including version lookup, and report cleanup
before returning. Never log raw authority. Compare row-local event defaults
separately from terminal outcome and physical preexisting journal bytes.

## Independent native evidence after approval

The approval companion editor alone owns
`tests/deskproof/private/launcher/approval_steps_darwin.odin` and a separate
staged-only `tests/deskproof/private/desktopdelivery/local/approval_clock_steps_darwin.odin`
for local private predicates. The approval replay editor alone owns the
five R/approval files assigned in private seams (wire, fixture, replay,
records and approval test). No other editor or file in this proposal.
Keep existing standalone tests and markers. Coordinator stages digest-bound
copies with the approved foreground entries, separately from ordinary
discovery. No product test declarations, scratch rewrites or harness edits.

* Exercise the actual factored predicates at deadline 800000000000 with
  0, 199999999999, 200000000000, 200000000001, expiry minus one, equal
  and plus one, equal successive values and 200000000001 back to
  200000000000 at each edge. Include zero deadline and max(u64) edges.
  Check unchanged prior and full state on a probe versus abort on a real
  veto. Keep the original ordered up/A/B byte lengths 2/1/1 without
  padding, swapped A/B and independent digest change, embedded NUL refusal
  and distinct job digest. Use valid command argv for real sessions.
* Run one real foreground parent and one stable command Session per
  history. Capture actual accepted samples from that session and local
  callback arguments, independently bracket with raw reads and check
  order, deadline, cuts, user pointer and exact grant. Include same-tick
  acceptance without requiring it physically. Keep real negative, lost
  and delayed replies, spent retry and independent peer counts. Use
  bounded event coordination for expiry. In a local fixture let successful
  consume run past a real short grant deadline before returning success,
  require the final local veto even with nil or always-accept observer.
  Separately veto each observed cut synchronously with an otherwise live
  grant. Assert no later cut on refusal. These prove enforcement and
  wiring separately from impossible-to-schedule raw regression vectors.
* Run real decisions with independent caller, run, nonce, verified, root,
  verb, sequence, source, desired, transaction, review and deadline edits.
  Record earliest refusal and attempt count. Keep incompatible upgrade,
  wrong rollback, interrupted fresh, exact and expired Recover, fenced,
  aliased and foreign physical preimages. Probe acquireConflict and
  consumeConflict from new descriptions under the holder, require Busy
  for competitor and unchanged holder. Include preview, Status, Complete,
  multi-effect continuation and workspace controls.
* At consume and final veto compare independent before/after pinned names,
  devices/inodes, full control/state and pending bytes or absence, journal,
  receipt, slots, member identities, metadata and scratch inventory.
  On success use existing created callbacks and the next loop's cancelled
  entry before observation to read the first durable change under lock,
  then record publication and cleanup separately. Count calls independently.
  Exercise substitution during the veto callback returning true, failed
  release and unchanged identity controls. Assert all Outcome fields and
  lease/close balance. A callback refusal cannot stand in for a post-spend
  veto. One terminal apply result cannot witness intermediate effects.
  Retain any unavailable cut as a failure.
* Keep the original lost-reply, repeated consume, dispatched/stutter,
  tampering, contention and interrupted-upgrade tests, frozen argv failure
  and minimized histories. Preserve command_cut and command_witness.py
  with all arguments, pins and digest checks, argv and over-window refusals,
  post-swap receipt A sequence 2, unchanged preview, empty desired refusal,
  fresh exact Recover consuming once, original A/B inodes restored,
  scratch cleared, Unchanged and repeat Complete without another consume.

## Gates left open

Apply the entire [private seams gate list](deskproof-private-seams.md#cleanup-and-coordinator-gates)
and repair acceptance unchanged. Coordinator alone resolves the checkout
build root before HOME isolation, uses private run.XXXXXXXX, umask 077,
isolated HOME, TMPDIR/TMP/TEMP and XDG, offline synthetic inputs and no
visible desktop. Keep generated artifacts and complete logs under .raven.
Close, join and reap owned resources before freeing or cleaning only the
private run. Preserve first divergence and every cleanup failure.

Require current formal.py evidence for both starts, ready Veil, definedness,
exhaustive safe, Rust 1000 × 60 seed 12345 per start, all 39 directed
approval cases, Rust-first noSpentLoss and noApprovedRecovery refutations
20000 × 60 seed 42. Keep all other starts, proofs, bounds, negatives,
mutations and marker counts. Two heavy slots globally, 180 seconds per
search, no identical timeout retry, one isolated kill retry and documented
single-model fallback only under the existing rules. Reuse only intact
matching inputs, transitive imports, options, tools and pin. Separately
require current consumer replay, exact inventory and row totals, terminal
exits and full log paths. Keep scoped Odin check/vet, changed and importer
tests with fatal bad memory, applicable sanitizers, safety, packages and
check modes at -o:none. Preserve release mode and defer full discovery,
remaining proofs, models, mutations, acceptance and one complete mise run
test to final integration. This design records no execution or verdict.
