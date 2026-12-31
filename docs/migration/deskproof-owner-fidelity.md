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

**Only update the free physical arm of acquire.** Set `readyBytes` to
`empty` alongside existing reply retirement. Keep free exactly owner zero
and epoch below two, every nextStamp field including persisted profile,
accepting, fault and retired resets and the lock event unchanged. Effective
ready is already empty on entry. PROCESS absence and decoded false follow
from init and the physical death guards. Assert these facts instead of
adding a reset that could hide a lost PROCESS. Keep frozen, wire,
submittedAt and expired unchanged. Keep all nonwinning states identical.
Do not clear bytes on crash, stop, selection invalidation or failed write.
Retain shutdown's distinct success and failure effects.

## Client boundary

Use `physicalInit → acquire(1) → hostAttach(true) → publish(1,true)
→ freeze → submit(0) → renameOpen → readProcess → retireProcess
→ rotate(true) → deliver(true) → takeAck → publishAck(true)` as prefix R.
REPLY echoes A generation 1 nonce 1 challenge 1. READY now has challenge
2. Append `changeSelection(2) → publish(1,true) → read(2)`.
`set_stamp/update_selection` (248–272) clear stale mailbox authority,
and `poll_owner` (378–425) refreshes READY without removing the previous
REPLY. At read, effective and named READY agree with B generation 2.
The old Waiting branch (owner.qnt:180–189) sees a wrong nonce, current
owner readiness and no expiry. It returns Waiting even though the client
still holds A. In `attach_owner` (92–134), after deadline, chain, flock,
client lock, private READY and root/lock checks, line 120 refuses the
submitted request before line 121 reads REPLY. A stale reply on disk is
an independent observation even when the client never reads it.

**Only narrow the result branch for Waiting.** Keep the read enablement
`s.reply != absent`, existing Attached expression and precedence, event
fields, physical identity update, abstract consumption and Refused fallback.
Use the following condition after Attached fails.

```quint
s.physical and nonce != s.reply.nonce and s.ready == s.stamp
  and not(s.expired) and bound(s.frozen, s.ready, s.expired)
```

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
Strengthen safe additively for physical Elected (empty effective and named
READY, absent PROCESS and reply, no decode), present physical reply
(equal to frozen), and Waiting (physical read, different nonce, live
current READY and matching frozen identity, spelling out the identity
fields independently of bound). No new state, action, guard or input limit.

| New run | Stimulus and required observations |
| --- | --- |
| physical_election_fault_run | Use the submitted crash history above. Check old bytes after crash, absence immediately at Elected and after attachment, then Refused, fault, no acceptance or READY after failed publication. Preserve OPEN and its original submission epoch throughout. |
| physical_election_publish_run | Crash before submit after freeze. Check old bytes then absence at takeover, absent wire and unchanged frozen request. Publish successfully and check only epoch 2 READY. Submit old frozen at epoch 2 and claim through all three cuts. Require refusal and zero callbacks. |
| physical_election_preserve_run | From R, acquire(2) is Held and probeLock(2) Contended. Both keep READY and REPLY. Crash retains both, acquire(2) removes both. Attach and publish at epoch 2, crash again. HistoryLimit and a free Acquired probe leave those bytes and owner zero unchanged. |
| physical_read_current_run | From R, unchanged selection A, read(2) waits, read(1) attaches despite rotated challenge. Require unchanged reply and no extra callback. |
| physical_read_switch_run | From R switch to B. Check empty effective READY and old named bytes, then republish B. Both read(2) and read(1) refuse with the original reply intact. |
| physical_read_return_run | From R switch B then A and republish. Check generation 3 against frozen generation 1 with equal profile and epoch. Both nonce probes refuse. |
| physical_read_expired_run | From R expire with READY unchanged. Both nonce probes refuse and leave REPLY intact. |

Use the same physical history for successive observation probes. Never
resume a terminated native client or issue another Open to simulate a
probe. Include native isolated incarnation mismatch with otherwise equal
stamp and nonce controls at the client check. Re-election itself removes
REPLY, so do not enable a read from absent reply to construct that case.
Require controls that detect restoring either old expression, clearing
bytes early, always refusing wrong nonce, comparing challenge at read,
or checking profile alone. Preserve failures and compare the same stimuli
before and after, including the first differing field and passing preimage.

## Scope and evidence

The separate contract editor owns only `tests/deskproof/owner.qnt` for
this amendment after design review. The seven additions give 44 names
(23 original plus 14 existing physical plus 7). Preserve the original
relations and inventory independently, including abstract wrong_nonce_run
ending Refused and physical_drain_before_claim_run waiting then attaching.
Keep init, physicalInit, step alternatives, every guard, old safe conjunct,
event and projection field, fault classes, two contenders and epochs,
lock replacement, A/B/A, MAX and exhaustion, stopped probes, all expiry,
detach, callback, ack, shutdown, challenge replay and takeover cuts.
Keep noAttach, noFence and noABA with their original witnesses. No change
to any other lane, proof, fixture, discovery, tooling, pin or gate.

The coordinator retains the review's old evidence and exact source inputs.
The reported 280533 and 3648189 states describe earlier checks only.
Preserve the sub-10000 target and report excess without truncation.
Keep the 91c35e60 owner regression receipt, original, prefix, preimage and
logs immutable and outside positive discovery (aba_run step 8, s.wire).
Preserve both new disagreements separately. Retain complete originals,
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
  Check that changing READY between reads prevents attachment.
* Preserve disputed schedules explicitly. For example, with replaced
  lock and old private READY, lines 168–169 can refuse before retirement.
  A selection change before republish can still leave old READY readable.
  Never claim those states equivalent to successful election or to the
  republished history. Retain their checks and stop on impossible mappings.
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
