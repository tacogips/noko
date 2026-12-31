# Darwin owner retirement and READY evidence

## Invariant and review boundary

Erase observations from a run with the same inputs, native results and
interleaving. The ordered operations, operands, decisions, lock scopes,
waits, mutations, transfers, returns and cleanup must be identical, including
every failing prefix. A reached call has exactly one entry and, if it
returns, one completion even on failure. A skipped call has a witnessed
predecessor. No disk snapshot proves an attempt. No witness authorizes a
transition. In particular only the exclusive winner past the prior pin
check may retire election records. Poll failure precedes service exit and
exit precedes release of owner custody.

This amendment to `c5c6a8e2` uses the integrated staged ABI at
`9792d750` (equivalent to `ee80f10d`). Keep [owner observation](deskproof-owner-observation.md),
[owner fidelity](deskproof-owner-fidelity.md), [private seams](deskproof-private-seams.md#owner),
[transport](deskproof-transport.md) and [launch ABI](deskproof-launch-abi.md)
including all predecessor obligations. No new model state, action, algorithm
or theorem. The incoming serving report names a different implementation
revision. Its checks do not certify this tree. At that integrated ABI,
`deskproof_serve` emits
only init and pre-election free probes, then labels **any** otherwise
observed step unavailable at `owner.election.retirement_attempts`.
`bound_rows` independently rejects other operations. Neither proves which
retirements ran, or even that a lock row was reached.

Request separate review of three extensions to the earlier private scope.

* In `odin/appservice/owner_darwin.odin` factor the complete open body,
  close accounting, poll entry, failure and exit, and thread existing
  observation specialization through the reached record calls. Keep
  signatures, service binding, Desktop_Owner layout and imports. To stay
  under 1,000 lines move the contiguous private election implementation
  to same-package `owner_election_darwin.odin` if necessary. Keep the public
  wrappers in place and include any new file in source and mutation pins.
* In `odin/appservice/owner_files_darwin.odin` expose the outcomes inside
  the existing record bodies by the same specialization. No change to
  owner_record_darwin.odin, codec, platform bindings or dependencies.
* Complete the single staged `tests/deskproof/private/appservice/owner_steps_darwin.odin`
  overlay and the previously assigned checkout files under
  `tests/deskproof/replay/owner/` (itf, replay, fixture, wire and owner
  tests). The coordinator separately owns entry verification, staging and shared
  descriptor recovery below. No production import of the overlay, link or
  replay. No other lane edits implied.

## One execution, two instantiations

Use the existing empty Owner_Unobserved value and compile-time `when`.
Ordinary callers including unrelated record users instantiate only the
empty type even at -o:none. The staged caller supplies a synchronous
borrow of fixed, zeroed, per-invocation slots. Keep concrete types and
encoding in the overlay. No exported probe, runtime observer branch,
global, callback, effect table, injected result, duplicate loop or source
rewrite. Use one body per operation. Pass actual arguments once to that
body and sample **its parameters** on entry. Recording a constant beside
a call would miss a changed argument. Use a distinct slot per caller site
and occurrence, including nested cleanup. Preserve actual order across
sites with checked sequence numbers, duplicate and overflow latches.
Never reuse a slot until sealed. Overflow fails evidence without changing
execution. Carry only initialized values by copy. Never retain a cstring,
slice, descriptor owner, row, pointer or arena view.

Record the directory FD value against the live pinned run description,
actual name bytes (bounded through NUL for the closed names and generated
temp), kind when present, supplied length and bytes, and actual return.
Use a bounded inline copy of known local storage or fixed name bytes,
no allocation or new system call. Reject unknown names, bad lengths,
wrong directory, aliasing and wrong kinds. Check identities independently
outside the body. Do not dereference an invalid argument to collect
evidence. Preserve existing errno branches immediately after the syscall,
especially flock/contended, ENOENT and EINTR. Carry native errors only
where sampled at source, with availability distinct from success. No
second clock, decode, stat, draw or lookup as a substitute.

### Election and custody

Move all of desktop_owner_open (292–336) into one private generic body.
The public wrapper forwards home and allocator unchanged. The overlay's
free, in-budget election calls that body once. Preserve the following
order and sample the reached arguments and results.

1. Allocate, initialize app/dir/lock to -1, retain the caller's home and
   allocator, start Refused and arm the original local defer there.
   Open app, check metadata and pin, open run and check metadata, open
   and validate app.lock, pin it, check chain, then nonblocking exclusive
   flock. No cleanup on allocation failure. No close of a negative fd.
2. Only contention enters attach_owner with its one real five-second
   deadline. Preserve client open, deferred close fault, held flag,
   request, 15 ms continuations and exact echo confirmation. Non-election
   explicitly closes once, clears the local pointer and returns the
   attach result only on clean close. A takeover with client close fault
   refuses through the original defer. Both winning routes recheck chain.
3. Read READY kind 1 once. Save raw status, decode outcome and returned
   pair. Only Private tests root then lock, short-circuiting on mismatch.
   Record both compared pins when reached. A mismatch refuses before
   **any** retirement. Missing and Unsafe continue to the loop. A malformed
   private record can thus be removed while an unsafe name fails retirement.
4. Keep the one loop over READY, PROCESS, REPLY. Index the slots by
   occurrence and compare the actual name separately. Stop on first
   false. Three successful Missing calls mean three attempts and zero
   unlinks. Preserve partial removal on later failure. Then check OPEN
   and only if safe OPEN_LOCK. Neither is retired. Draw owner ID and
   incarnation before testing either for zero. Require update_selection
   before setting Elected and transferring the sole owner.
5. All other untransferred owners close through the same defer. Sample
   cleanup in caller-owned slots surviving return, never mutate a named
   return in defer. Factor desktop_owner_close through a private body to
   capture incoming fault and each reached dir, app, lock close separately
   in order even after failure, then free once with the saved allocator.
   Keep nil success and the original aggregate result. A false close
   solely from a prior service fault must remain false publicly. Distinguish
   it from a failed descriptor close in owner_drop, crash and final cleanup.
   Invalidate the moved handle once, never retry a close or free twice.
   Any uncertain release fails cleanup. Never unlink app.lock.

Keep the independent pre/post probes on separate checked descriptions,
including OPEN_LOCK while the client holds it. A held probe, free probe
or two-epoch history limit never runs an election. Check contention
after transfer, free custody after refusal, and exact prior bytes on
pin refusal. Remove owner_lock's blanket assumption that every refusal
has unchanged files. Require the actual reached prefix and disk effects,
and fail any incompatible row. Compare matched fresh public and observed
opens, including takeover, allocation failures, wrong prior root and lock,
malformed and missing READY, each unsafe retirement position with earlier
private names, unsafe OPEN/OPEN_LOCK and late selection failure.

### Record operations

Keep existing private entry points for unobserved users. Specialize only
the transitive path from measured calls. Attach slots to prior read,
refresh read/write/clear, both client READY reads, REPLY lookup, OPEN
submission, PROCESS pre-clear/read/consume, rotation, ack, exit and each
election retirement. Keep fixture writes and witness reads separately
identified. Record actual OPEN to PROCESS rename directories and names
and the subsequent sync FD as well.

| Body | Required evidence and order |
| --- | --- |
| read_rendezvous and read_record | Capture open result, Missing only for ENOENT, checked descriptor and size, initialized prefix length and bytes actually read, post-check and stable size/ctime/mtime when reached, close and File_State. Preserve len + 32 bound, partial reads, EOF and EINTR. Only Private calls record_decode on the actual 250 bytes with the actual kind. Return its exact value even when decode rejects late and maps to Unsafe. Never treat unread padding as input. |
| retire_record | Capture file_at and valid metadata when available. Missing succeeds without unlink or sync. Unsafe fails without either. Private calls unlinkat once with the actual dir, name and flags. Only success calls sync_record(dir). Distinguish failed unlink with retained name from removal followed by failed sync. |
| publish_rendezvous and publish_record | Capture actual Rendezvous, kind, encoded buffer and target before writing. Preserve random temp creation, exclusive no-follow open, mode, bounded partial writes and EINTR, total, checked temp, file sync then unconditional close of an opened FD. A failed open arms no cleanup. Check destination only after successful preparation and close. Unsafe refuses. Capture both rename operands, result, moved and conditional directory sync. A moved file survives failed sync. |
| Deferred temp retirement | Arm immediately after successful open as today. Run only if unmoved, after close, with its own nested retirement slots. Keep its ignored result separate from the outer bool. Seal completion outside the call after defers. Never count this as election or shutdown. Flag residual temp or failed cleanup independently. |

Preserve sync_record's 32 tries. Count helper calls separately from
native attempts. Where attributing an inner failure capture the reached
status at that site, including actual checked_file/file_at results,
without inferring a hidden errno from the outer bool. No requirement to
instrument unrelated lock setup internals. Compare the full buffer with
the checkout codec and named bytes independently, including on a false
publication with a visible move.

## READY and service lifetime

Replace owner_ready_step's hand-written chain/update/stamp prefix. Split
poll_take at the existing boundary before state lock into the common
chain, stopping, update_selection prefix and locked capture. Chain failure
is poll failure, stopping is successful early termination, a false update
still proceeds. Share the attached-stamp load under state. In a real poll
keep that lock continuously through copying the local ack when attached
and unconditionally clearing accepted. An isolated refresh takes just
the stamp under state and calls the same poll_ready under selection.
It cannot transfer an outstanding ack or run drain or claim. Mark this
as an isolated region. If a whole prefix is required and transfer cannot
be empty, report the conflict. No staged boolean changing production
mailbox behavior.

* No owner requires measured free custody and no eligible publisher.
  Wrong target requires measured contention on the current pin. Neither
  calls refresh. For stopped or failed service record actual stop signal,
  owner stopping and fault separately and show the service cannot enter
  another turn. Require unchanged named files and zero publication.
  These are admission observations only. A missing handle or a signed
  target alone cannot certify Refused. If a native poll result is required
  where there is no caller, report unavailable.
* For the current live owner retain the actual prefix, captured stamp,
  prior cache and poll_ready pair. Changed to zero clears cache then
  retires READY. Unchanged zero skips retirement. Both successful zero
  paths end without readiness. Detached or exhausted generation must
  use those real paths. Changed nonzero fills cache and draws before
  publishing. Zero draw fails earlier. Unchanged nonzero skips the write
  even for a negative target. Both continuing paths require the real
  Private reread and full equality. Preserve stale named bytes separately
  from invalidated authority. Never infer readiness from more alone.
* A negative target requests a fault opportunity only at a reached
  publication. Compare skipped writes to the applicable start, including
  physical unchanged Ready. A reached failed physical refresh or rotation
  yields Refused with failure handling. Eligible failed physical ack
  yields Fault. Ineligible ack skips writing and is Refused. A wrong
  site, reread failure or post-move failure cannot satisfy a requested
  pre-move failure. Do not manufacture the logical publication_run or
  failed_rotation_run state if real failure changes fault or accepting.

Extract two private service regions from owner_run (508–529). Keep its
loop, actual stop argument, selection critical sections, break, deferred
unlocks, 25 ms wait and string result. On a false poll call the first
region under selection, set fault, set_stamp({}), signal_stop(stop),
then break and unlock without waiting. Sample before/after including
mailboxes, signal and cached READY. Do not call desktop_owner_stop in
its place. The second region runs under separately acquired selection
at exit, including pre-stopped entry. Set stamp empty, check chain,
conditionally retire READY, save released, then OR !released into prior
fault even when prior fault was true. Preserve "desktop-owner" iff
fault. No app.lock close. Successful Missing retirement counts as
Retired even with prior fault. Broken chain is zero attempts.

Use those same regions synchronously with the real service signal.
Record failure at its own row before any exit. Stop uses the public
stop call. Shutdown requires actual exit eligibility and consumed poll
locals, runs exit once and records retirement separately. Never repeat
a completed exit to satisfy a second shutdown(false) history. Preserve
the last selected identity across invalidation, fault and death with
separate observations of the cleared live stamp. Crash and replacement
abandon locals and close without exit. Abort unwinds owned locks and
resources without performing a future row. Compare pre-stopped and
failed whole services with split controls, including prior fault with
both retirement outcomes and retained contention until close.

## Failure stimuli and limits

Observation cannot cause an I/O error. Keep the unsafe-name control
separate. It can show refusal at destination check or Unsafe retirement.
Moving READY aside makes Missing retirement succeed. Neither demonstrates
a failed operation against intact private READY. No permission, ACL or
immutable flag changes, descriptor exhaustion, races, changed path or FD
arguments, fake clocks, forced random values, syscall substitution or
production fault switches.

For an equivalent failure require a real error on the original operation
in the private case. A separately reviewed fixture would need a filesystem
capable of denying a single selected namespace operation before mutation
while preserving the existing Darwin locking, identity, ownership, mode,
timestamps, read and sync semantics. For example, deny the temp-to-target
rename after normal temp close and destination check, or the checked
READY unlink after Private. Require a recorded native failing return,
same directory and target pins and bytes on both sides (including genuine
absence for initial publication), no following directory sync for that
failed move or unlink, normal temp cleanup including its own sync, and a
successful matched twin. Disarm before the next operation and on every
exit. Require separate evidence for visible move/removal with sync failure.
No such facility is established or authorized by this proposal. No new
mount, helper, privilege or shared setup is assumed.

Until a demonstrated equivalent stimulus is reviewed, stop unavailable
before an unsupported destructive attempt. Never let a requested failure
perform an ordinary successful write and then roll it back. Split the
existing refresh and rotation at the publication call if needed to
observe the actual draw and short circuit first, keeping the same private
prefix and suffix in production. For ack use poll_ack_eligible before
poll_ack_publish. For shutdown(false) even a missing name cannot supply
a failed private unlink. Retain physical_failed_ready_run,
physical_election_fault_run, physical_rotation_fault_run,
physical_ack_fault_run and physical_read_retire_fault_run as open
at the first unsupported cut. Exercise reachable suffixes independently
without credit for the missing prefix.

## Complete the existing consumer

One worker-free, synchronous history per sealed case. Use selection
then state, release state before any IO, callback exceptions only as
already required by desktop_owner_deliver. Carry one selection lock
across a composed poll. Track lock acquisition explicitly through every
early return. Preserve the actual poll locals and sealed previous cuts
across owner_dispatch's probe reset. Do not reset a live obligation,
reacquire selection recursively or use a later row to choose a branch.

* Continue take through validation and drain before OPEN. A fresh physical
  claim requires empty transfer and drain. After a drain continue the
  same suffix once. Distinguish a completed isolated drain from a parked
  composition. Do not strand selection in Drained when there is no OPEN.
  If completing a whole poll, require the actual Missing check before
  release. A queued OPEN cannot be silently claimed at the ack row.
  If the next operation conflicts with a retained obligation, stop at
  schedule. Allow real state-only detach, stop, delivery and expiry
  between cuts. No writer under selection. Do not discard an error from
  owner_read_process. Retain invalid decode for mandatory PROCESS
  retirement before validation, then report the first discrepancy.
* Preserve logical consume, reply and read separately. In replay_challenge_run
  a full poll would drain accepted before claim. An isolated claim cannot
  demonstrate that ordering as a whole poll. Keep the unavailable
  correspondence and physical_drain_before_claim_run separately.
  In replaced_lock_run the old win conflicts with real prior pin refusal.
  Keep the failure, physical_prior_pin_run, physical_prior_records_run
  and physical_prior_missing_run. Do not clear READY to obtain the win.
  Keep stopped consume, logical Held at exhaustion, stopped generation
  versus MAX and any impossible interleavings as independent obligations.
* Bind selection from the real catalog, same-profile and A/B/A changes,
  persisted B after death and existing eligible pre-freeze MAX fixture.
  Keep the last actual selected profile on invalidation with generation
  zero and report the actual empty stamp separately. Check both MAX
  mailboxes and stopped refusal with zero callback. Bind epoch to transfer,
  lock symbol to checked replacement and each challenge to its immutable
  publication history. Compare all owner, incarnation, catalog, member,
  root, lock, profiles, materialization and full profile fields.
* Keep frozen, submitted, wire, PROCESS, decoded, claim, pending, accepted,
  local ack and echo separate. Capture actual submittedAt on successful
  submission. Compare faults 0–3 on wire only. Bind deadline once, retain
  real expiry including expiry before submit. Require original OPEN pin
  and all 250 bytes at aba_run 8, stale refusal and zero deliveries.
  Capture actual callback input, count, return and echo. Never derive
  called from Delivered. A fixture REPLY read supplies last.input only.
  It is not a client lookup. Preserve each actual client attempt including
  logical retry and terminal slots currently lost in owner_client_step.
  Validate both READY reads, exact echo, nonce, deadline, chain and
  lock probes in order. Keep physical Waiting, logical wrong-nonce
  deadline refusal and logical reply consumption distinct. Never delete
  REPLY to simulate consumption or restart a terminated client.
* Retain complete ITF validation before effects, lane 1 schema 3 starts
  1/2, zero budget and worker, one NDPF exchange per index including
  repeats. Send only existing action, op and explicit operand. Replace
  the blanket election failure and init-only decoder restriction together.
  Preserve existing init bytes and pre-election probes. Handle pre-lock
  READY refusal and probes after death independently of epoch zero.
  Freeze positive site codes and golden field layouts on both sides
  before implementation. Keep the five ordered groups from transport,
  with election retirements in group 2, poll and exit evidence in group
  3 and client samples in group 5. Include actual chronological indices
  across groups. Use checked storage within MAX_BODY, fail on truncation
  or overflow, never drop occurrences to fit the current 2048-byte buffer.
* Require absent before only at init, prior actual continuity thereafter,
  actual event and post-image in declaration order, all 19 state and six
  event fields including empty values. Reconstruct independently from
  native witnesses and check safe and the full read table. Under the
  pinned case walk no-follow and check named and opened metadata, full
  mode, uid, link count, stable pins, exact lengths and bytes for every
  neighbor at the stopped cut. Only proved ENOENT means Missing. Preserve
  short, unsafe, oversized and IO error separately. No raw capabilities
  in diagnostics. Reject missing, extra, duplicate, reordered, misbound
  and malformed observations. Mutate each operand, byte field, occurrence,
  attempt, completion, return, status, error, skipped suffix, post-state,
  cleanup and chronology independently, including swapped names with
  identical Missing results and failed sync presented as no move.

Preserve the public historical route and its unavailable cuts. Never
reroute to the staged lane on failure. Abort at the first discrepancy,
retain cut, row, occurrence, preimage, original, prefix and cleanup
failures. Keep the historical aba_run loss at 8, public ready.native_cut
at 3 and current election gap distinct. On success require N comparisons,
Close, actual request EOF, complete cleanup, Closed(N,0,0), reply EOF
and exact normal zero wait. Track failed partial setup and abort cleanup
instead of dropping owner_cleanup results. Keep both complete logs and
process and companion receipts.

## Separate coordinator work on launch custody

Keep the frozen transport unchanged. In `9792d750` (equivalent to
`ee80f10d`), `tests/deskproof/private/appservice/owner_steps_darwin.odin:713–782`
defines `deskproof_serve :: proc() -> bool`. It accepts with
`link.accept(&server, .Owner)`, defers server abort, returns false on
failure and on Close returns `link.closed(&server, errors, live) == .None`
after owner cleanup. Preserve `deskproof_owner_serve_abi` including its
typed assignment and non-nil assertion. Keep
`tests/deskproof/transport/owner/main_darwin.odin:7–9` verbatim.
False exits 1 and true returns normally with status zero, as specified
in [transport](deskproof-transport.md) lines 45–49 and 230–238.

The coordinator must build that real entry at `odin/deskproof_entry`
with only the owner overlay added to staged appservice
(`tests/deskproof/transport/stage.py:46,264–273`). Verify the exact
manifest delta, executable identity, pins and hashes, and exact marker
sets including the ABI test and four staged owner controls. Keep the
two private generation MAX tests separate and unchanged. A scratch main
or type check cannot establish launch success. Require the full close
and wait evidence above, including image recheck
(`transport/link/session_darwin.odin:767–784,913–926`).

In owner/itf_darwin.odin projection_owned starts false and becomes true
only **after** bind and launch_info. In link/session_darwin.odin
open_bound sets projection_consumed only **after** NDPP validation and
matching. Thus malformed NDPP after successful private bind already
leaves 12 with the checkout. Preserve replay_private's close there,
including when open fails. The actual gap is earlier, including invalid
NDPL, identity, argv, allocation, trace open/read/close or bind. Exporting
a route from a valid launch alone cannot recover a malformed launch.

Request independent review of shared checkout startup and link custody
before changing the frozen boundary. Coordinator owns
`tests/deskproof/replay/main_darwin.odin`, `transport/link/session_darwin.odin`,
transport controls and stage.py/test_stage.py under tests/deskproof.
Coordinate the affected bound adapters as one transfer change.

1. Stage already knows the exact pass_fds set and restores its own saved
   slots. Keep unbound empty, bound public 9 only and private 9 and 12.
   Reserve those numbers at bound process entry. Before argument checks,
   allocation, opening files or any possible slot reuse, take one local
   inventory of inherited slots for cleanup only (F_GETFD, distinguish
   EBADF from error). This requires demonstrated exclusive startup
   through that point, including runtime initialization. If that cannot
   be guaranteed, require an independently reviewed exec-time custody
   handoff from stage before any reuse. Never discover ownership by
   probing a possibly reused number in a lane or on error.
2. Keep one move-only local guard through all early returns. Pass it by
   borrow through bound dispatch, replacing duplicated lane close flags.
   Route exclusively by sealed NDPL image combination, recheck identity
   at bind and require matching inherited set. Malformed launch fails
   without route, spawn or fallback. Close all known owned slots even
   then. Unknown custody fails the gate. Keep 9 through sealed_plan.
   No change to argv, wire, open/accept signatures or public route.
3. Immediately after link.open returns, success or error, disarm 12
   exactly when client.projection_consumed is true. Link owns the one
   close from successful validation onward including later failures.
   Otherwise the guard closes it once, before final diagnostics where
   applicable. Explicitly finish cleanup before returning status, preserve
   first error and all close errors, invalidate once. No blind close of
   public 12, post-close probe, retry or reliance on process exit.
4. Require subprocess controls for public, private and unbound, malformed
   9 with and without inherited 12, missing/truncated/wrong-digest 12,
   wrong lane/start, pre-bind failures, failures either side of transfer,
   close errors, success and deliberate slot reuse with an unrelated
   sentinel surviving cleanup. Check ownership counts, diagnostics,
   no unauthorized spawn, parent restoration and actual EOF/reap.
   Recheck all shared consumers and refresh affected receipts separately.

## Remaining gates

Retain all staged split, malformed-decode, stale-wire and confirmation
controls, public takeover, mailbox, shutdown, failed poll, prior pins,
generation, private markers and two-open importer controls. Require whole
versus split comparisons on equivalent fresh fixtures and independent
negative mutations. Keep the original regression immutable. Coordinator
owns scoped check/vet at -o:none, fatal bad memory, allocator failure,
ASan and TSan, safety, package and check-mode gates.

Keep [Phase 1 and Phase 2](deskproof.md) in order. Require independent
re-review and coordinator acceptance before dependent implementation.
Preserve the following evidence separately.

* **Positive inventory.** Keep model check, Rust safe simulation from
  each of `init` and `physicalInit` with 1,000 samples and 1,000 ITFs
  each at depth 60, seed 12345 (61 rows including init at full depth),
  then Rust directed `_run$` tests at seed 12345. Require exact nonempty
  inventories including all 52 directed names and 629 rows in the
  [transport length table](deskproof-transport.md#inventory-and-dependency-order).
  Preserve exhaustive definedness and safe under the same step from
  both starts. Target fewer than 10,000 states including trace fields.
  Earlier counts of 280,533 and 3,648,189 in [owner fidelity](deskproof-owner-fidelity.md)
  leave that target open. Never truncate. Require fresh differential
  replay of every row of all three sets against the integrated consumer.
* **Negative witnesses.** Require actual Rust-first violations at
  20,000 samples × 60 steps, seed 42 per predicate from the original
  init and retain all additional historical scopes and negatives.
  Preserve every assertion in `tests/deskproof/owner.qnt:335–360`,
  including attach_run reaching Attached, fence_run refusing the old
  epoch on the same lock and aba_run refusing the live generation-1
  input at generation 3 on the same profile and epoch. Keep the directed
  witnesses in positive discovery separately from refutation results.
* **Historical regression.** Freeze `tests/deskproof/regressions/owner/receipt.baseline`
  and its inputs and logs (source `91c35e60`, probe `e70b2738`, directed
  seed 12345). For aba_run retain the archived 10-row original and
  9-row prefix failing at zero-based step 8 on `s.wire` (both exit 1)
  and 8-row passing preimage (exit 0). Keep baselines outside positives.
* **Diagnostic cuts.** Preserve the public `ready.native_cut` reports
  in `.riela/incoming/deskownerrun9.log` at aba_run 3, sim/1 9 and
  physicalInit/0 19 (`replay/owner/replay_darwin.odin:192`). Retain
  failing prefixes of 4, 10 and 20 rows and preceding 3, 9 and 19 rows
  respectively, with full inputs. Require separate evidence for each
  preimage. For staged aba_run the first lock is index 1 after init
  (2-row diagnostic prefix, 1-row preimage). The blanket unavailable
  branch in `owner_steps_darwin.odin:765–774` at `9792d750` and checkout restriction at
  `replay/owner/replay_darwin.odin:552–556` explain the expected limit.
  No observed verdict follows from source inspection. Never credit
  a prefix, unavailable cut or historical reproduction as full replay.

Reuse only intact identical formal evidence. Key current replay separately
by revision, consumer, dependencies, fixture, traces, options and tools.
Require terminal status and complete log path for every check. Keep the
180-second search and two-heavy-job limits, no verdict on timeout,
existing retry and engine rules, proofs, mutations, discovery, acceptance
and the single full suite at final integration. This proposal supplies
no execution evidence or approval.
