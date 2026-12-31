# Observing one Darwin Open and one owner poll

## Invariant for independent review

Erase test observations. For the same starting objects, interleavings and
native results, each caller must still make exactly the same ordered calls,
under the same locks, with the same arguments, short circuits, mutations,
waits, return values and releases, including on failure. Each observation
belongs to the invocation that made it. A stopped prefix has no effects
from its suffix. Neither an observer nor a saved copy can authorize work.

In particular a READY refresh cannot consume queued OPEN at the refresh
cut. An attached poll takes and clears accepted before validating READY,
drains that local ack before inspecting OPEN, retires PROCESS before
checking the request, and publishes a changed challenge before deciding
pending under state. A submitted client observes named records and real
lock custody. Its lookup and final checks cannot be inferred from the
presence of REPLY or the service's idea of readiness.

This is the reserved review in [private seams](deskproof-private-seams.md#owner),
lines 478–491. Baseline `2ce7dfb6462668c253407fa49b86997adfcc63f9` has
`odin/appservice/owner_darwin.odin` SHA-256
`9bee25a54bc7c52a7e5471452a291f28fb87b9279adf1d4d5af71265f18c9d8c`
and [owner.qnt](../../tests/deskproof/owner.qnt) SHA-256
`fdd7fea847b081a7a26ea53a6b60f4c4553afe693453421958c660a236dcb59a`.
Keep [base](deskproof.md), [repair](deskproof-repair.md#owner),
[owner fidelity](deskproof-owner-fidelity.md), [transport](deskproof-transport.md)
and [launch ABI v1](deskproof-launch-abi.md) in full. No new machine,
action, theorem, algorithm, observable in the model or changed product
behavior. This document requests review only.

## First differences to preserve

Use zero-based ITF indices including init. The preserved 91c35e60
`tests/deskproof/regressions/owner/` receipt, logs, original identity,
prefix and preimage stay immutable and outside positive discovery.
At `aba_run` 8 the old observation lost all of s.wire. A whole poll
can account for it, but that log cannot identify which poll did it.
Today's replay/owner/replay_darwin.odin:204 instead stops at
`ready.native_cut` at 3. Its explicit unavailable branches at 229,
232, 241 and 244 identify later missing observations. These are source
locations, not new execution results. Preserve both failures separately.

| Prefix | First observation required there |
| --- | --- |
| aba_run 1–3 | Actual election, host attach, READY publication and private reread. No OPEN inspection by the refresh operation. |
| aba_run 4–8 | Freeze generation 1, submit at epoch 1, switch B then A at generations 2 and 3. At 8 compare refreshed A and the same OPEN pin and all 250 original bytes. No claim, rotation, callback or ack. |
| aba_run 9 and physical_aba_run 9–11 | Logical consume versus physical rename, read, consume. Retire the old request, refuse generation 1 against 3, no pending or delivery. |
| attach_run 6–10 | claim.native_cut at consume, rotate.native_cut at 7, real delivery at 8, ack.native_cut at reply 9 and read.native_cut at 10. Check each even if an earlier gap blocks integrated replay. |
| physical_drain_before_claim_run 6–18 | Rename/read/consume at 6–8, rotate at 9, deliver at 10, second submit at 11, take at 12, publish at 13, stale claim at 14–16, Waiting then Attached. At 12 both local ack and wire exist. At 13 REPLY exists and OPEN is untouched. |
| physical_failed_ready_run 3–4 and physical_election_fault_run 7–9 | Failed refresh then successful retirement in the first. In the second, election clears prior READY before attachment and failed republication. OPEN survives all three rows. |
| physical_rotation_fault_run 9–10 | Failure after claim retains old named READY, no pending. Successful shutdown retires READY without clearing fault. |
| physical_ack_fault_run 11–13 | Transfer, failed reply publication, failed retirement. Check lost local ack, empty accepted, absent REPLY and retained named READY separately. |
| physical_read_retire_fault_run 13–17 | Stop, failed retirement, independent contention probe and both reads. Retained READY permits lookup despite fault. Compare successful retirement at the same indices in physical_read_retired_run. |

Run shorter independent controls for inaccessible later cuts. They cannot
credit a skipped row. Keep the first differing field, actual cut and
occurrence, last passing preimage, exact prefix and full original.

## File boundary and call shape

* The only proposed production edit is private extraction in
  `odin/appservice/owner_darwin.odin`. Keep attach_owner and poll_owner
  signatures and callers. Use package-private procedures and value locals
  for the contiguous regions below. Leave Desktop_Owner layout, exported
  surface, imports, record and file helpers, clock, signal, selection,
  delivery and all other packages alone. No trace API, injected operations,
  test flag, new runtime switch, callback, global or thread-local recorder.
* The sole staged addition to appservice is
  `tests/deskproof/private/appservice/owner_steps_darwin.odin`. It owns
  the private fixture, observation storage, input codec, synchronous
  dispatch, cleanup and reply encoding. Only the transport-required
  deskproof_serve entry is visible to the staged main. All observation
  declarations stay private. No overlay in normal builds or the original
  private harness. No source rewriting, copied production bodies, alternate
  implementation, imports of replay or access to expected rows.
* Under `tests/deskproof/replay/owner/` the adapter owns itf_darwin.odin
  (strict reader and binding), replay_darwin.odin (dispatch and comparison),
  fixture_darwin.odin (public fixture and resource checks), wire_darwin.odin
  (independent record checks), owner_darwin_test.odin (controls).
  Only the first two add the transport link import. Retain itf_darwin_test.odin
  unchanged. Coordinator owns the separate transport/owner/main_darwin.odin
  entry, staging, link, receipts, routing and checks. No changes here to
  those, replay main, generation_max_darwin_test.odin, cases, harnesses,
  other lanes, models, proofs, discovery, tools or pins.

Use ordinary private helper results where the caller needs them. For
example a client iteration returns a terminal flag and the existing
election value, with continuation represented only internally. A poll
region returns whether to continue and, on exit, the original bool.
Default or uninitialized output must never grant success. Keep stamp, ack,
decoded status and request in the caller's locals, passing only the
needed values or synchronous borrows. Do not add a resumable service,
step selector, shared cursor or effect table to production.

Where a result loses information (two paths both wait, for example),
use a **compile-time specialization** of the same private body. Pass an
empty private value type in the ordinary instantiation and a pointer to
overlay-owned fixed storage in the staged instantiation. Use Odin
polymorphic type selection and compile-time `when` to exclude *all*
observation statements for the empty type, including at -o:none.
Only the overlay defines the concrete snapshot type. The specialized
statements may only copy already evaluated scalar or fixed-array locals
into fresh slots. No calls out, reads back into decisions, extra clock,
errno, lock, randomness or IO. Preserve short circuits by splitting
expressions into successive tests only where each operand is reached.
Keep flock failure adjacent to contended(), including its errno semantics.
Check the ordinary instantiation independently without overlay symbols.
Reject a design needing a nullable runtime sink or per-build source patch.

At each measured call record entry and return separately, in execution
order, including site, actual operand identity, returned status and value.
Use fixed slots per site per single iteration or poll with checked order
indices and an overflow/duplicate failure latch. Never overwrite an earlier
sample. Seal each snapshot after its region, before reusing locals. No
copy of an owning object, raw pointer, mutable buffer or borrowed row.
The staged caller may pause **between** the same extracted regions for
independent checkpoints. It cannot condition a native guard on a trace
answer. A composed control calls the unbroken production composition and
compares the same site's sequence and effects against the split traversal
on equivalent fresh fixtures. Compare actual identities within each run,
their equality relationships across runs. No extra IO in the product
or recording path. Independent test reads happen outside those paths.

## Client, owner_darwin.odin 92–135

Keep open_lock(OPEN_LOCK) once before the loop. Negative fd refuses
without close. Register the existing deferred close once, setting o.fault
on failure. Keep held and request across iterations, initially false
and zero. Factor the loop guard and one body including the guard's
single open_live evaluation into one private attempt. Only continuation
reaches the caller's one 15 ms sleep and next guard. Keep the original
absolute deadline from desktop_owner_open (5 seconds). No resubmission
or new deadline on retry. Split final confirmation as a separate private
tail called immediately only after exact live echo.

| Reached operation in order | Native result and independent checks |
| --- | --- |
| open_live(deadline), owner_chain | Either false refuses immediately. Require zero later calls. Expiry precedes chain. |
| Nonblocking exclusive app.lock flock (2 or 4 bitwise combined) | Acquisition elects only with zero request nonce, otherwise refuses. Non-contention error refuses. Only actual contention proceeds. Check custody independently even after stop or shutdown. |
| If !held, same flock on client | Success latches held. Busy continues to sleep without checked_file or READY. Other errors refuse. Already held skips flock. Every held pass validates OPEN_LOCK by checked_file, failure refuses. |
| First read_rendezvous READY kind 1 | Require Private, stamp.root == o.pin and lock == o.lock_pin in order. Missing, unsafe or either pin mismatch continues without lookup. Separate a broken chain from a valid chain with mismatched disk pin. |
| No submitted nonce | Copy ready, replace expiry with deadline, draw nonce once. Zero refuses without publish. Failed OPEN kind 2 publication refuses. Success continues without REPLY lookup even if a reply exists. |
| Already submitted | Full request.stamp equality then private incarnation equality, mismatch refuses before lookup. No challenge comparison here. Read REPLY kind 3 once. Nonprivate, unequal **entire** Rendezvous or failing first reply lifetime check continues. Record which tests ran. |
| Exact live echo tail | Reread READY kind 1 once, require Private, same request stamp, same incarnation, owner_chain, then open_live(reply.expiry) again. First failure refuses, all true attaches. No second separate lock, profiles or challenge equality added. |

Use a separate client with original pinned app/run/lock descriptions
and held serialized open.lock, never the elected owner's flock description.
Prove contention from other descriptions. Preserve original pins across
replacement. For each physical read use a fresh local copy of the same
submitted request varying only the probe nonce. Release any newly won
app probe lock on every exit, preserving the serialized fixture and
original pin witnesses. Do not resume a terminal client. A continuation
is one Waiting observation before sleep, never a new election value.
Composed public calls must still sleep and ultimately terminate.
For tail controls, stop after the actual live echo, change only stamp,
incarnation, chain or real expiry separately, then call the same tail.
Also vary challenge alone and a valid separate record lock alone. Check
the unchanged successful case and each first skipped suffix.

Check both directions of physicalReadSafe independently. Expired, broken
original lock chain or dead holder refuses without lookup. Under contention
missing or ineligible disk READY waits without lookup. Eligible stale
identity refuses both nonces before lookup. Bound wrong nonce waits
after lookup, exact frozen echo attaches only after final validation.
Demand present physical reply equals frozen, unchanged s and retained
bytes on every read. last.input is the pre-read reply even for zero
lookups. Compare current, A/B and A/B/A, unpublished switch, stop,
retired, retirement fault, expired and dead histories. Do not use
accepting, host attachment or effective READY as custody evidence.

## Poll, owner_darwin.odin 353–425

Keep owner_run's stop loop, selection lock around the entire poll,
unlock before signal_wait(stop, 25), break on failure without waiting,
and separate exit critical section. poll_owner remains a straight-line
composition with early returns. Extract these contiguous operations once.
The overlay uses those same operations at the listed boundaries.

| Region and row | Required operations, return and observation |
| --- | --- |
| Entry and takeAck | Failed owner_chain returns false before stop. Stopping returns true before refresh. Otherwise call update_selection once and continue even on its false result. Start zero stamp and ack. Under state, only if attached copy o.stamp and o.accepted, always clear o.accepted. Save attached, before, locals and after under that lock. Unlock before all IO. InFlight requires the actual transferred image, no publication yet. |
| ready | Compare captured stamp to o.ready.stamp. On change clear o.ready first. Changed to zero returns retire_record(READY) directly. For nonzero set stamp, incarnation, lock_pin, profiles and materialized, draw fresh challenge. Zero short-circuits publication, otherwise publish READY kind 1. Either failure returns false with the actual mutated memory retained. Unchanged skips all writes. Zero remaining returns true. For any continuing nonzero stamp reread kind 1 and require Private and full equality with o.ready or return false. Pause before ack. |
| publishAck or logical reply | Use the captured ack. Test nonzero nonce, matching captured stamp, live expiry and !owner_stopping in that order. Only then publish REPLY kind 3 unchanged. Failed publication returns false before OPEN. Skipped publication continues without writing. Observe ack leaving scope, exact echo on success, prior named reply on skip and all disk effects on error. Never put the local back into accepted. |
| renameOpen | file_at(OPEN) Missing returns true. Nonprivate returns false before retirement. Private requires retire_record(PROCESS) even if absent, then log_renameat OPEN to PROCESS in the same dir, then sync_record(dir). Stop false on the first failure. Record rename and sync separately. Renamed requires both, OPEN missing, same PROCESS pin and bytes as submitted, decoded false. A visible move with failed sync is a different cut. |
| readProcess | Call read_rendezvous(PROCESS, 2) once. Retain the actual pair by value including invalid decode. Compare PROCESS unchanged. Read and decoded in model histories require the real successful read. Never infer decode from a file's existence. |
| consume (retireProcess) | Always retire PROCESS even on bad decode. Failure returns false before validation. Then check Private, full captured stamp, o.incarnation, o.ready.challenge, lock, profiles, materialized, live expiry in order. First mismatch returns **true** with no claim, rotation or callback. Success keeps this exact local for rotation. PROCESS missing, decoded cleared. last.arg across all three cuts is the original submission epoch. |
| rotate | Draw directly into o.ready.challenge. Zero or equal to request challenge returns false without publishing. Otherwise require READY kind 1 publication or return false. Only then lock state and check attached, !stopping, current o.stamp == request.stamp and live expiry again. Assign o.pending only on all true, otherwise leave it alone. Unlock on return true. Compare old and new challenge bytes, publication and pending separately. Detach or expiry can prevent queueing after successful publication. |
| poll failure and shutdown | On false the caller under selection sets fault, set_stamp({}), signal_stop(stop), breaks and releases selection. At exit reacquire selection, set_stamp({}), compute released by owner_chain then conditional retire_record(READY), finally OR !released into prior fault. Return "desktop-owner" iff fault. Observe released independently even with prior fault. Exit never closes app.lock. |

Use the same private failure block and exit block if needed to stop
between those two caller actions. This limited extraction in owner_run
requires explicit approval with the poll change. Preserve the actual
signal argument, lock scopes, break and return in the caller. Never run
exit early to create a fault observation. A pre-stopped service exercises
the whole exit separately. Check success and failure with and without
prior fault. A combined fault result cannot count retirement attempts.

### Scheduling without inventing a poll

One synchronous staged fixture per history, no worker, pulse or second
consumer. Keep a single owner of selection and of the outstanding locals.
After each reached region the staged caller records its value result
and releases **state** before any transport or fixture work. While
continuing one poll keep selection held across the checkpoints, including
take through READY validation and drain, rename through read and retirement,
and claim through rotation. Under selection sample selection fields
directly. Sample mailbox fields under state in the existing lock order.
Never call an observer that reacquires a held mutex. No independent
reader accesses another process's memory. No sleeping or protocol IO
under state. Only the independent consumer opens checkpoint witnesses.

A ready row measures through refresh/validation only, with no implicit
drain or claim. For an isolated refresh use the factored operation with
the actual attached stamp under the proper locks. Distinguish that
operation from a whole service turn. If starting a composed poll, include
the entry and transfer, demonstrating an empty transfer where required.
A takeAck parks the real prefix before refresh. publishAck continues
through validation and drain. For a fresh physical claim execute the
entry, validation and empty drain first. When continuing after drain
use that very suffix without repeating the prefix. Carry captured stamp
and request across cuts even if host attachment changes. After a completed
isolated region release selection before public select/change. Never
unlock and relock in the middle of a composed poll to admit a writer.

Use only the current dispatch and actual retained operands. A later
independent operation may start afresh only from a completed boundary
with no outstanding obligation. Never run a suffix speculatively.
If a row requires an impossible interleaving (for example a second
transfer during a live claim), a new refresh that would change the
required preimage, or a selection call while the poll must hold selection,
report the first unavailable cut. For actual state-only detach, stop or
delivery use the public call at a state-unlocked boundary. For expiry
wait on the original real deadline. On crash abandon the in-flight
locals, release owned locks and close without service retirement. On
close or abort unwind each retained resource once without completing
unsent operations. Never turn teardown into a modeled transition.

Keep init's historical operations separate from physicalInit. Exercise
logical consume by the same claim regions as a unit, logical reply by
the real drain and logical read as the single client observation with
logical reply consumption only. Keep wrong_nonce_run's Refused and the
physical Waiting distinct. A continuation cannot certify a terminal
refusal. For logical wrong nonce require the real retry loop through
deadline refusal and retain the earlier waiting observation separately.
Do not apply that wait to physical probes. Preserve replay_challenge_run's
outstanding accepted work at isolated claim, replaced_lock_run's historical
win, and abstract Held at exhaustion. Report any native disagreement,
including prior-pin refusal, an unavoidable drain, or a different fault
or read result. Never erase a disk file, suppress an effect, project a
future row backwards or replace either contract to reconcile them.

## Election, identity and failure evidence

Keep desktop_owner_open:138–181 and desktop_owner_close:185–193 as the
public controls. Check allocation and initial negative descriptors, app
and run metadata, checked app.lock pin, chain then nonblocking flock.
Preserve non-contention refusal and contended attach. Non-Elected closes
once, clears the local owner and returns the original result only on
clean close. Elected via attach still checks client close fault. Both
winning paths recheck chain, read prior READY, refuse a Private mismatched
root or lock before retirement, retire READY, PROCESS, REPLY in order
stopping on failure, reject unsafe OPEN then OPEN_LOCK, draw both fresh
identities, check nonzero and update selection before transfer. Keep
the original deferred cleanup for all untransferred owners, dir/app/lock
close attempts in order even on error, original allocator and one free.
No unlink of app.lock. No newly enforced prior-record condition.

Probe Held at contention before entering the client loop. Probe a free
description separately from the two-epoch HistoryLimit. For prior pin
refusal require the complete unchanged history, zero retirement attempts,
free probe and retry. For a win compare empty named and effective READY,
PROCESS and REPLY absent, no decoded local, preserved queued OPEN and
submittedAt, fresh epoch and persisted selection including B. Retain
pre/post-submit takeover, replacement with and without prior READY and
failure of the next publication. Probe through stop, successful and
failed shutdown, then death. Use real separate descriptions, checked
name and fd pins and closes. Never infer a flock result from bytes.

**Limits of the two extractions.** A before/after file pair proves
visibility, not an attempt on an absent name. The two bodies cannot
count election retirements. If required, separately approve a narrow
wrapper in the same owner file around the existing election body,
with desktop_owner_open calling its ordinary specialization and the
staged test calling the identical body with per-call slots around the
prior check and each actual retirement. Keep the whole defer scope in
that body. Compare against public open on matched fixtures. No reproduced
loop in the overlay. Without that approval mark the count unavailable
at the first election requiring it. The same rule applies to the caller
failure/exit blocks above. No implied authority to edit other functions.

Count reached calls and returns, failed returns, actual delivery callback
entries and results, selection callbacks, READY samples, lookup, flock,
validation, publication, rename, explicit sync and retirement by site.
A skipped site has a witnessed short-circuit predecessor and zero attempts.
A false return still completed a call. A successful Missing retirement
does not prove unlink or fsync. Do not count internal reads, retries,
temp cleanup, closes or syncs from a composite bool. Capture native errors
only where actually exposed. open_live gives a bool and its argument,
not the raw tick. Keep all three client lifetime sites distinct. No
extra tick as the original sample. Exact internal ticks, errno hidden
by a helper or individual close failures masked by fault require separate
review at their source if demanded. Missing observations stay unavailable.

| Fault stimulus | What can be certified |
| --- | --- |
| submit 0/1/2/3 | Use the frozen READY layout and controlled nonce, original deadline, then respectively unchanged, lock device bit, materialization bit or expiry 1 on wire only. Compare all bytes, original frozen image and actual submission epoch. No manufactured service failure. |
| Missing, unsafe, malformed, short, replaced names, busy locks, expired deadline, detach or stop | Exercise real separate fixture cases at the corresponding guard. Compare native File_State separately from witness detail. A malformed read need not be Missing. Failures earlier than the intended site cannot earn that site. |
| ready(false), rotate(false), publishAck(false) | Require the actual reached publication failure **before rename** and unchanged prior target, observed memory, fault and mailbox effects. Same READY skips writing even with negative target in physical mode. Ineligible ack skips publication. A failed post-rename directory sync can leave new bytes visible. Preserve those bytes and fail an incompatible row. |
| shutdown(false) | Require an attempted failure before unlink with retained READY, distinct from broken chain, already absent success, or unlink followed by failed sync. Preserve contention, REPLY and OPEN. Successful retirement after fault can leave fault true. |

Use only private scratch name faults with demonstrated equivalence,
exclusive custody, saved pins and bytes, exact restoration and cleanup
on every path. For example an unsafe destination can exercise the
publish_record destination check in an isolated negative control. It
cannot stand for failure against an intact private target. Renaming a
target away to force Missing makes retirement succeed. No immutable
flags (including the current replay shutdown fchflags technique), mode
changes, substituted return, fake clock, forced random result or race.
The unchanged owner_files_darwin.odin hides temp write/sync/close,
publication rename and final sync behind one bool, and unlink/sync behind
another. Owner-level snapshots cannot force or attribute those inner
faults. If no equivalent real fault is available leave that row red
pending independent review of a scoped operation wrapper. No such file
edit, syscall interposition or injected error is authorized here.

## Independent consumer and acceptance

Bind the exact staged production set plus the one overlay and entry.
Follow launch ABI v1 including source and executable pins, isolated
offline case and six child directories, separate output, sealed NDPL on
checkout 9 and private NDPP from 12 to peer 9, requests 10 and replies
11. Owner lane 1, current schema 3, start 1 or 2 with empty initial
operands, zero wait budget, no worker. Bound public stays public with
only launch 9. Decide once by reviewed identity before effects. No
fallback. Keep all path, size, time, log, custody and descriptor limits.

Checkout strictly validates the complete ITF before dispatch. Cross-check
the sealed start with init. Both starts have last.op init. One NDPF pair
per index, init then dispatch even on equal rows. Send only op and its
explicit operand per transport. In particular no expected input image,
submittedAt, result, choice of generation branch, future row or trace
path. Select consume from actual start and retained claim, generation
boundary from actual eligibility. Check request hash, direction, index,
exact lengths, positive frozen codes, ranges and end. No stutter or
pipelining. Keep ordered cut groups 1 chain/locks/stamps, 2 retirements
and OPEN, 3 READY/mailbox/claim/rotation, 4 callback and echo, 5 client.
Within each group check exact site, occurrence, attempted, completed,
native error and typed payload, including skipped suffixes. Reject missing,
extra, reordered or duplicated evidence. Return unavailable or failed
with first cut, error and cleanup count when evidence is incomplete.
Never encode unavailable as observed zero.

At init require absent before, lock 1 and the complete initial image.
Then verify previous actual to current before continuity, actual event
and actual after recursively in declaration order. Compare all 19 s
members and all six last members including absent values, echoed and
called. Independently verify safe and the read table, identities, counts,
resource balance and unchanged neighbors **before** sending another row.

* At stopped checkpoints independently open no-follow from the pinned
  case, check descriptor against name, device/inode, uid, full mode,
  link count, length, stable metadata and complete bytes, including kind,
  little-endian fields, profile length and padding. Only ENOENT under a
  proven parent establishes missing. Invalid witness fd cannot do so.
  Distinguish unsafe, short, oversized, changed and IO error. Preserve
  exact separate READY, OPEN, PROCESS and REPLY images. Compare capabilities
  privately and identify mismatches by field only.
* Bind symbols to measured identities per epoch and immutable image.
  Compare owner and incarnation separately, root, lock and profiles
  pins, materialization, full profile, catalog revision, member and
  selection generations, challenge, nonce and expiry. Map challenge
  by the original publication and actual rotation for that history.
  A newly generated READY on selection refresh does not rewrite an
  older image's challenge. Never stamp all records with today's counter.
  Keep cached o.ready, effective readiness, named bytes and retained
  selection distinct. Preserve the last selected identity after stop
  and invalidate authority on change even before republish.
* Keep frozen, submitted, processing, decoded, claimed, pending, accepted,
  local ack and echoed snapshots separate. At freeze retain the actual
  eligible READY and serialized client identity. Bind the deadline once
  at submission, never renew it. Distinguish elapsed expiry from a
  malformed wire lifetime. An expire before submit cannot grant fresh
  life. Compare real time results and report unexpected expiry. Check
  exact reply against original request with only record kind changed.
* Use desktop_owner_attached, observe, select and change on the real
  catalog. Check same-profile preservation, A/B/A, both MAX mailboxes,
  unchanged MAX then invalidation to generation zero, and stopped
  generation probe with no callback. Use the existing live pre-freeze
  boundary fixture only. Use desktop_owner_deliver with a counting
  synchronous acceptor under the existing state lock, no reentry.
  Check zero calls on denial or expiry, one on acceptance or rejection,
  pending consumption, accepted image and no duplicate delivery. Test
  stop, detach and expiry at each allowed cut. Never infer called from
  Delivered or count fixture reads as production lookups.

Keep the original malformed ITF and projection controls, public mailbox,
prior pins and retirement, stop and retirement, ABA queued Open, public
client exact reply and refusals, private generation tests and app shell
two-open composition. Require unmodified public caller coverage including
client contention before submission, acquisition before versus after
submission, real waits and service failure cleanup. Compare split and
whole poll with accepted plus queued OPEN, stale claim, invalid decode,
failed refresh, drain, retirement and rotation. Preserve every prior
mutation control. Additionally corrupt each returned field, occurrence,
order and status separately. Require detection of skipped reread, early
lookup, acceptance on display identity alone, treating rotated challenge
as changed selection, draining after claim, clearing wire at refresh,
wrong submission epoch and reporting a failed sync as no move.

On mismatch abort without another operation. On success require N
checkpoints, Close, actual request EOF, cleanup, Closed(N,0,0), reply
EOF and exact normal zero wait. Preserve first error and every cleanup
failure, both complete logs, hashes, companion.json and process.json
under the shared rules. Join all public test workers before freeing
stable backing. Account for every descriptor, allocator and scratch
object even on partial setup. No free or reuse on uncertain custody.

Independent approval and coordinator gates precede dependent work.
Retain all 52 directed files / 629 rows with exact names and lengths,
both 1,000-trace depth-60 sets at seed 12345, every historical negative,
both starts' definedness and exhaustive safety, directed seed 12345,
noAttach, noFence and noABA Rust-first witnesses at 20,000 × 60 seed 42
and all predecessor scopes. Keep the state-count target open without
truncation. Preserve the existing formal evidence keys, limits, engine
and retry rules. Key current replay separately by checked revision,
consumer, dependencies, fixture, traces, tools and options. Require
complete log paths and terminal statuses. Preserve all private marker
sets, public and importer tests, scoped check/vet at -o:none, fatal bad
memory, allocation and sanitizer controls, safety, package and check-mode
gates. Full discovery, proofs, mutations, acceptance and the single full
suite remain with final integration. No execution verdict or approval
is supplied by this design.
