# Physical Open election and client observation

## Invariants

1. On return from a successful physical election, READY, PROCESS and
   REPLY are absent. OPEN, if queued, is byte-for-byte the old submission.
   Election cannot renew the frozen client or acknowledge its request.
2. For a live submitted client observing a valid current READY on the
   pinned chain, a different selection stamp or incarnation ends the
   attempt before reply lookup. Only a client still bound to that READY
   can wait on a wrong nonce in this read domain. Attachment requires
   the exact live echo and final revalidation. Reads never consume the
   named reply. Challenge rotation alone does not change selection.
3. Physical election requires exclusive acquisition and a compatible prior
   READY pin. A private prior record with a different root or lock pin
   forbids retirement and transfer. This pin refusal preserves the entire history.
4. The submitted physical client requires a live deadline and contention
   on its pinned app.lock. Only disk READY supplies the client-visible
   stamp. While the lock remains held, missing READY permits a wait for
   either nonce without consulting REPLY. No client observation restores
   service authority, delivers work or changes disk state.

This revision of `d2b65ba7` addresses both findings in
`.riela/formal-owner-fidelity-review.json` in addition to the original pair.
Both P1 findings in `.riela/incoming/formal-deskphase-one4.json` stand.
The reviewed `18db90911d6f78f0cab015be5a8efefa55ef6288` and inspected
`f07acd698ed8b6bd13ed42c78ae32424923fe0f8` have identical
`tests/deskproof/owner.qnt` and `odin/appservice/owner_darwin.odin`.
The histories below are source deductions, with no new execution verdict.
This proposal supplements [deskproof](deskproof.md) and
[its repair](deskproof-repair.md). Preserve both in full, including
[Open ownership](desktop-runtime.md#one-local-owner-and-the-interface-shared-by-screens)
and [native composition](desktop-runtime-interface.md#native-composition).

## Election boundary

In `owner_darwin.odin:138–181`, the retirement loop is at **172–174**,
after contention handling, chain recheck and prior READY pin validation.
Every path returning Elected passes it. Only the exclusive winner retires
the three names. Missing succeeds, unsafe refuses, private requires unlink
and directory sync (`owner_files_darwin.odin:99–107`). OPEN is checked
and left queued. Fresh owner ID, private incarnation and successful
selection observation still precede transfer. Closing descriptors on
death does not perform service shutdown retirement (185–193, 353–375).

Take `physicalInit → acquire(1) → hostAttach(true) → publish(1,true)
→ freeze → submit(0) → cut("crash") → acquire(2)`. Just before the last
edge effective READY is empty, named READY still holds A at epoch 1,
and OPEN holds the frozen request submitted at epoch 1. At the same
lock inode, epoch 2 wins. In `owner.qnt:28–38` the old update drops
reply but inherits the epoch 1 READY bytes. Native READY is missing.
The next successful publication hides this difference in the final
takeover assertion. Instead append `hostAttach(true) → publish(2,false)`
with a failure before rename. The old model keeps epoch 1 bytes again.
Disk remains empty. A failed directory sync *after* rename can leave new
bytes visible (`owner_files_darwin.odin:110–end`, publish_record).
Record such a cut separately and leave any unmapped result open.

**Physical acquire in priority order** (`owner.qnt:28–46,236–246`).
Keep the action enabled. Emit `event("lock", who, absent, result, absent)`
on every branch. Only Elected changes `s`. In native acquisition pin
the app root, open run, validate and pin app.lock, then validate the
chain before nonblocking exclusive flock (145–159). On contention only
a client still without a submitted nonce can return Elected from
attach_owner and proceed to the same chain recheck (100–102, 167).

1. A nonzero owner gives Held, including during stop and after shutdown.
   This is the contention cut before the attach loop. With owner zero
   and epoch at the two-incarnation limit return HistoryLimit before
   attempting another election. Keep the independent flock probe enabled.
2. For owner zero and epoch below two, acquire the named lock exclusively,
   recheck the chain, then inspect prior READY. With the fixed root, define
   `badPin = s.physical and s.readyBytes != empty and s.readyBytes.lock != s.stamp.lock`.
   If badPin, return Refused with `s' = s`. Close the contender's descriptors
   (144, 185–193). No retirement, OPEN inspection, new identity, epoch
   advance, fault reset or callback occurs. Native controls also vary
   the prior root alone. Compare device and inode for each pin.
3. Missing READY or matching pins permit the existing successful path
   in this domain. Gate both the result and the update on winning.
   Retire READY, PROCESS, REPLY in that order, check OPEN and OPEN_LOCK,
   then establish fresh identities and selection. Set readyBytes to empty
   alongside reply retirement. Keep every nextStamp field including
   persisted profile and the accepting, fault and retired resets.
   Effective ready is already empty. PROCESS absence and decoded false
   follow from init and the physical death guards. Assert both instead
   of resetting them. Preserve frozen, wire, submittedAt and expired.
   Native failures after retirement starts need separate disk observations.
   The earlier pin refusal gives no rollback guarantee for those failures.

For example, `physicalInit → acquire(1) → hostAttach(true) → publish(1,true)
→ cut("replaceLock") → acquire(2)` ends Refused. Owner remains zero,
epoch 1, named lock 2, prior READY lock 1. A free probe and retry still
give Acquired then Refused. Replacing before publication permits election.
Crash on the same inode permits election even with old private READY.
Keep bytes on death, stop, selection invalidation and failed pre-rename
write. Retain shutdown's distinct success and failure effects.

**Historical acquisition and consumption.** Under init keep the original
free predicate, Elected update and Held fallback. In `replaced_lock_run`
the second contender still wins on lock 2, attaches the host and publishes.
Only consume then refuses the lock-1 request and removes wire. Keep
abstract consume and reply, including `replay_challenge_run` with accepted
work outstanding. Physical refusal at election never consumes OPEN.

After a physical win, preserve the separate poll order (378–425).
Check chain and stop, refresh selection, take and clear accepted under
state, refresh and validate READY, then drain ack before inspecting OPEN.
Publish only a matching live ack while running. Preserve early exits for
empty stamp and failed I/O.
For private OPEN retire any old PROCESS, rename OPEN to PROCESS, sync,
reread and retire PROCESS before validating the decoded request against
stamp, incarnation, challenge, lock, profile pin, materialization and
expiry. Only a valid claim can rotate and publish the challenge before
pending admission under state. Keep all three claim cuts and original
submission epoch even on stale refusal. Check zero callbacks there.

## Client boundary

Use `physicalInit → acquire(1) → hostAttach(true) → publish(1,true)
→ freeze → submit(0) → renameOpen → readProcess → retireProcess
→ rotate(true) → deliver(true) → takeAck → publishAck(true)` as prefix R.
REPLY echoes A generation 1 nonce 1 challenge 1. READY now has challenge
2. Append `changeSelection(2) → publish(1,true) → read(2)`.
`set_stamp/update_selection` (248–272) clear stale mailbox authority,
and `poll_owner` (378–425) refreshes READY without removing the previous
REPLY. At read, effective and named READY agree with B generation 2.
The old Waiting branch (owner.qnt:194–204) sees a wrong nonce, current
owner readiness and no expiry. It returns Waiting even though the client
still holds A. In `attach_owner` (92–134), after deadline, chain, flock,
client lock, private READY and root/lock checks, line 120 refuses the
submitted request before line 121 reads REPLY. A stale reply on disk is
an independent observation even when the client never reads it.

**Read decision** (`owner.qnt:194–204`). Preserve the sole enablement
`s.reply != absent` and `event("read", nonce, s.reply, result, absent)`.
The event records the pre-state image independently of native lookup.
Under init keep the exact old test for Attached (accepting, ready equals
stamp, reply bound to ready at current expiry, exact frozen equality and
matching nonce). Otherwise return Refused. Consume the logical reply
on either result. Under physicalInit leave `s' = s` on every result.

For a submitted physical probe use the first applicable row below.
Let D be `s.readyBytes`. The root and serialized client lock are valid
in this domain. The submitted client retains its original pins.
In a stable poll the two READY samples and deadline observations agree.

| Physical observation in source order | Result and REPLY lookup |
| --- | --- |
| Expired, broken pinned chain (including frozen lock different from named lock), or owner zero | Refused before lookup. Successful nonblocking flock with submitted nonce refuses at 100–102. A non-contention error also refuses. |
| Owner live, lock contended, client lock validated, D empty | Waiting for either nonce without lookup. |
| D present but its lock differs from the client pin | Waiting without lookup per 113. This differs from a broken chain. Replacement itself loses the owner and fails earlier. |
| Pinned D present but `bound(s.frozen, D, s.expired)` false | Refused before lookup on stamp or incarnation mismatch at 120. |
| Bound D, different probe nonce | Waiting after lookup because the reply fails exact equality. |
| Bound D, matching nonce and exact live frozen echo | Attached after lookup and successful final checks at 123–125. |

The last two rows rely on the independently required physical invariant
`s.reply == s.frozen` whenever present. Require explicit equality for
attachment. Outside these modeled images, a missing or nonexact reply
falls through to sleep at 131. An unsafe or wrong-root first READY also
skips lookup. Keep each native status distinct. After an exact live echo,
reread private READY, compare stamp and incarnation again, recheck chain
then expiry. Failure there refuses. No extra comparison of the rotated
challenge or the second record's separate lock field occurs at 124.
Check OPEN_LOCK identity at 111 before READY. A submitted client already
holds serialization. Failed validation refuses. Earlier contention for
serialization at 105–109 skips the body and sleeps at 131.

Use `s.stamp.owner != 0` for process custody of the lock, independently
of hostAttached, accepting, fault, retired, effective ready and PROCESS
file presence. Stop (322–331) clears mailbox work. Service exit (369–375)
attempts READY retirement. Neither closes app.lock (185–193). Crash frees
it, and replacement also breaks the original chain. Verify actual flock
through an independent description. Never infer liveness from stale files.

The client owns the original request. The nonce operand probes its
comparison without mutating frozen, OPEN or REPLY. In this single-request
domain freeze records a nonzero live request with valid chain and
materialization. Submit faults alter wire only. Only successful claim,
rotation, delivery and ack can produce a physical reply, so a present
reply equals frozen. Check that implication independently. The existing
bound predicate compares owner, epoch (incarnation), lock, profile and
nonzero generation plus request validity and expiry. It ignores challenge.
`desktop.odin:7–14` and `owner_record_darwin.odin:9–16` place challenge
outside Desktop_Stamp, whereas Quint nests it inside Stamp. Full model
stamp equality would break R. Keep challenge checks at claim and full
request equality at echo. Never substitute the display owner for private
incarnation. Waiting denotes one continuing loop iteration, never a
fourth native election result or the eventual deadline refusal.

## Additional directed obligations

Keep every existing run unchanged. Add these separately named physical
runs with intermediate expectations, checking safe at the disputed cuts.
Preserve the Attached invariant by stating its readiness obligation
separately for the two observers (`owner.qnt:268–287`). Always require
read, exact frozen input and matching argument nonce. Under init retain
`s.ready == s.stamp and bound(last.input, s.ready, s.expired)` verbatim.
Under physicalInit require the retained reply equals last.input, owner
nonzero, unexpired request, nonempty D pinned to the named lock,
`bound(last.input, D, s.expired)` and D owner and epoch equal the live
owner and epoch. When effective READY exists its original equality to
D and stamp still holds. Requiring effective readiness on physical
attachment even when absent would reject the pre-republish and stopped
histories below. Keep every service readiness and delivery invariant.

Independently check both directions of the physical read table on enabled
rows. For Waiting require a physical read, unchanged reply, live owner,
live deadline and intact client pin, plus either no eligible READY or
a bound disk identity and different nonce. For both bound outcomes spell
out nonzero nonce, chain, materialized, live, owner, epoch, lock, profile
and equal nonzero generation independently of bound. Check present
physical reply equals frozen even after death. For physical Elected
require empty effective and named READY, absent PROCESS and reply and
no decode. For physical lock Refused require owner zero, epoch below two
and retained mismatched READY. Assert full pre/post preservation on that
edge in directed expectations and replay. No new state, action, guard
or input limit.

| New run | Stimulus and required observations |
| --- | --- |
| physical_election_fault_run | Use the submitted crash history above. Check old bytes after crash, absence immediately at Elected and after attachment, then Refused, fault, no acceptance or READY after failed publication. Preserve OPEN and its original submission epoch throughout. |
| physical_election_publish_run | Crash before submit after freeze. Check old bytes then absence at takeover, absent wire and unchanged frozen request. Publish successfully and check only epoch 2 READY. Submit old frozen at epoch 2 and claim through all three cuts. Require refusal and zero callbacks. |
| physical_election_preserve_run | From R, acquire(2) is Held and probeLock(2) Contended. Both keep READY and REPLY. Crash retains both, acquire(2) removes both. Attach and publish at epoch 2, crash again. HistoryLimit and a free Acquired probe leave those bytes and owner zero unchanged. |
| physical_read_current_run | From R, unchanged selection A, read(2) waits, read(1) attaches despite rotated challenge. Require unchanged reply and no extra callback. |
| physical_read_switch_run | From R switch to B. Check empty effective READY and old named bytes, then republish B. Both read(2) and read(1) refuse with the original reply intact. |
| physical_read_return_run | From R switch B then A and republish. Check generation 3 against frozen generation 1 with equal profile and epoch. Both nonce probes refuse. |
| physical_read_expired_run | From R expire with READY unchanged. Both nonce probes refuse and leave REPLY intact. |
| physical_prior_pin_run | Use the minimal replacement history above. Check both lock pins, Refused, free probe, retry and unchanged epoch and bytes. |
| physical_prior_records_run | R → submit(0) → cut("replaceLock") → acquire(2). Preserve READY, REPLY and queued OPEN with submittedAt 1. Both reads refuse before lookup. |
| physical_prior_missing_run | physicalRequested → cut("stop") → shutdown(true) → cut("replaceLock") → acquire(2). Missing READY permits Elected on lock 2. Attach, publish and claim through all three cuts. Only consumption refuses the retained OPEN, with no callback. |
| physical_read_unpublished_run | R → changeSelection(2). With empty effective ready and disk A, read(2) waits and read(1) attaches. Both look up REPLY. Compare physical_read_switch_run after publication where neither looks it up. |
| physical_read_stop_run | R → cut("stop"). Probe Contended. With accepting false and disk A, read(2) waits and read(1) attaches after lookup. |
| physical_read_retired_run | R → cut("stop") → shutdown(true). Probe Contended. READY missing, REPLY retained. Both reads wait without lookup. Expire and both refuse without lookup. |
| physical_read_retire_fault_run | R → cut("stop") → shutdown(false) with failure before unlink. Require fault, retained READY and contention. Wrong nonce waits and exact attaches after lookup. |
| physical_read_dead_run | R → cut("crash"). Probe Acquired. Even with matching disk records and unchanged lock pin both reads refuse without lookup. |

Use the same physical history for successive observation probes. Exercise
one native loop decision per probe with a local copy of the submitted
request, varying only its nonce. Release any acquired probe lock. Never
resume a terminated native client or issue another Open to simulate a
probe. Include native isolated incarnation mismatch with otherwise equal
stamp and nonce controls at the client check. Re-election itself removes
REPLY, so do not enable a read from absent reply to construct that case.
Require controls that detect restoring either old expression, clearing
bytes early, always refusing wrong nonce, comparing challenge at read,
or checking profile alone. Also detect election on mismatched prior pin,
retirement before pin validation, unconditional refusal on lock 2,
use of service readiness for client reads, attachment after lock loss,
refusal on missing READY while held and lookup before READY validation.
Count retirement attempts even for absent names. Pair a broken chain
with a valid chain and mismatched record pin. Change stamp or incarnation
alone between READY samples and separately expire after exact echo.
Preserve failures and compare the same stimuli
before and after, including the first differing field and passing preimage.

## Scope and evidence

The separate contract editor owns only `tests/deskproof/owner.qnt` for
this amendment after independent approval of this revised design.
The 52 names comprise 23 original, 14
existing physical, the seven predecessor additions and eight new controls.
Preserve the original relations and inventory independently, including abstract wrong_nonce_run
ending Refused and physical_drain_before_claim_run waiting then attaching.
Keep init, physicalInit, step alternatives, every guard, all safe
obligations as split above, every event and projection field, fault classes, two contenders and epochs,
lock replacement, A/B/A, MAX and exhaustion, stopped probes, all expiry,
detach, callback, ack, shutdown, challenge replay and takeover cuts.
Keep noAttach, noFence and noABA with their original witnesses. No change
to any other lane, proof, fixture, discovery, tooling, pin or gate.

The coordinator retains the review's old evidence and exact source inputs.
The reported 280533 and 3648189 states describe earlier checks only.
Preserve the sub-10000 target and report excess without truncation.
Keep the 91c35e60 owner regression receipt, original, prefix, preimage and
logs immutable and outside positive discovery (aba_run step 8, s.wire).
Preserve both original disagreements and both review findings separately.
Retain complete originals,
seeds and minimized deterministic reproductions under the existing routing
rules. No historical mismatch counts as a pass.

Use the base individual formal.py sequence for owner only. Require check,
Rust safe simulation from each start (1000 samples and 1000 ITFs each,
depth 60, seed 12345), Rust directed tests (seed 12345), exact nonempty
file inventories, ready Veil, exhaustive definedness and safe from both
starts, and all three actual Rust-first refutations (20000 × 60, seed 42,
original scope and any additional historical scopes). Keep both histories
executable. Compare old and new verdicts and explain all differences.
Key by revision, model and transitive imports, options, tools and Raven
pin. Record engine, states, bounds, seeds, witnesses, complete log paths
and terminal exits. Reuse only intact identical evidence. Keep two heavy
slots globally, long last, 180 seconds per search, no identical timeout
retry, one isolated system-kill retry and the existing fallback rules.
Missing evidence or no verdict leaves the gate open.

## Native handoff after independent acceptance

Reviewers report only. Require independent approval of the exact checked
amendment and coordinator completion of scoped formal and proof gates
before dependent native work. The adapter owner starts only in
`tests/deskproof/replay/owner/`. Separate seam approval is required for
`tests/deskproof/private/appservice/owner_steps_darwin.odin` or
`odin/appservice/owner_darwin.odin`. Preserve ordinary callers, locks,
checks, order and cleanup with composed public controls. No protocol
change, exported test hook or new exact algorithm is proposed.

* Use one synchronous owner history in a private offline HOME, no service
  race. Hold selection across poll, release for public changes, transfer
  accepted under state before READY validation and drain before claim.
  Observe actual lock pins and flock, immutable request images, decoded
  records and named file presence before and after each cut. Prove absence
  by missing status. Keep unsafe, short and failed reads distinct. Compare
  full identities privately and never log capabilities. Check OPEN survives
  aba_run step 8 until rename, then stale refusal and zero callbacks.
* Exercise the real submitted-client decision and record whether reply
  lookup occurred. Check deadline, chain, contention, serialization,
  READY pins, full stamp and incarnation, exact echo, final READY reread,
  chain and expiry again. Keep 5 s Open, 15 ms client and 25 ms service
  waits. Distinguish poll continuation from final refusal without resending.
  Check that changing READY stamp or incarnation between reads prevents
  attachment. Challenge rotation alone must still allow an exact echo.
* Include prior-pin refusal, pre-republish, stop, retirement and death
  in ordinary differential comparison. Record contention, retirement
  order, lookup and final reread independently of event input. Retain
  every seeded row even when the client skips lookup. Report any
  divergence with its prefix and leave the gate open.
* Require strict typed input-only dispatch, independent init and every
  post-state including last, bytes, counters, calls, faults and cleanup.
  Reject malformed inputs and corrupt each observation to demonstrate
  detection. Remove follow-row prediction and projection rollback
  (replay_darwin.odin:308–330). Replay all directed and both seeded sets
  against the current consumer with exact file and row totals. Keep trace
  digests, consumer, production dependencies, build options, fixtures,
  tools, full logs and final exits separately from formal evidence.

The coordinator owns staging, routing, current replay, scoped native checks,
tests, safety, package and check-mode gates and final integration once.
All remain open. This document provides design evidence only.
