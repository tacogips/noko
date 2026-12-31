# Managed attachment and incumbent release

Design proposal only. Independent review, implementation and execution remain open.

## Decision

Preserve acknowledged Open and fence the attaching launch. Only an elected
owner can reach Jobs. Only the owner making a later release decision needs
proof that the incumbent left. Keep two distinct release contracts.

* A retained Odin guard that recorded attachment requires a valid process
  pair frozen at election and independent evidence of that exact process's
  departure. With no pair, keep the veto permanently for that guard. Never
  fill it in later.
* The foreground OfflineRun owns the actual launch across child exit.
  Enforce its existing independent release contract on the **real profile
  lock** as well as the existing probe. Keep the explicit independent
  incumbent confirmation and all other checks. This is the smallest
  production correction proposed here.

The request for a checked pair in the Jobs binding handoff is stronger than
the requirements for the app to acknowledge attachment. The current app
cannot meet that request. Keep it separately open for review. Do not claim
that a lock observation satisfies the Odin pair comparison, or add an
identity protocol solely to populate a guard about to be destroyed.

## What actually crossed the election boundary

In `odin/cmd/noko-app/main_darwin.odin`, loose startup calls
`appservice.desktop_owner_open(home, a)` directly. Managed `desktop_elect`
uses the approved run's home, obtains the guard and session, takes
`generation_observe` and requires an accepted
`generation_startup_check(guard, session, .Election, &before)` before
profile access. It reobserves after open and passes the actual enum to
`jobs.generation_election(guard, session, &after, election)`. Keep the
second full check even on contention. Failed observation, Stop, loss,
wrong session or drift cannot authorize continuation. Close any rejected
owner once and report cleanup failure. An Open already delivered can have
had an effect even if the final check fails.

Trace in `odin/appservice/`:

1. `owner_darwin.odin` exposes
   `desktop_owner_open(home: string, a: mem.Allocator) -> (^Desktop_Owner, Desktop_Election)`.
   `owner_election_darwin.odin::owner_open` pins the App root, its private
   run directory and named lock, checks the chain and tries nonblocking
   exclusive flock. Only contention enters `attach_owner`. A retry can
   elect only before submission. Acquisition after submission refuses.
2. `attach_attempt` checks the five-second deadline, chain and contention,
   serializes clients on pinned open.lock and reads private READY with
   matching root and lock. Freeze the request with fresh nonzero nonce and
   expiry. The incumbent checks the claimed Open against selection,
   incarnation, challenge, lock, profiles, materialization and expiry,
   rotates READY's challenge and queues eligible work. Only live main-thread
   acceptance in `desktop_owner_deliver` permits a later eligible reply.
   `app.processing` is the claimed request.
3. Require the exact private reply echo, live expiry and the final
   `attach_confirm` reread of private READY with matching stamp and
   incarnation, chain and deadline. READY's challenge may already have
   rotated. Preserve waiting versus refusal, the existing comparison set
   and cleanup order in [owner fidelity](deskproof-owner-fidelity.md).
   Failure closing the client or temporary owner prevents Attached.
4. `owner_files_darwin.odin` checks private files and stable reads.
   `owner_record_darwin.odin` defines the 250-byte v1 record. Neither it
   nor the enum conveys a process pair. The private random incarnation,
   stamp owner, challenge, file birth and lock pin cannot identify a PID.
   `desktop_owner_launch` and `desktop_owner_resources` borrow elected
   descriptors. Neither is callable with a usable owner after attachment.

| Actual result after cleanup | Required managed result and effects |
| --- | --- |
| Refused, nil | Refuse startup, exit failure, no success terminal or Jobs. Preserve the guard's preceding veto if present. |
| Elected, non-nil | Require Accepted and Sibling. Retain the sole owner through bound constructor, services and borrowers. Revalidate sibling and approval before publication. Stop and physically join before owner close and Joined. |
| Attached, nil | Require Attached at Election. Latch attached, fenced and Stopping. No new runtime, service, shell, sibling selection, Jobs, reservation or spawn. Free the home copy and attempt only Attached settlement. |
| Inconsistent result or failed later check | Fail closed, unwind owned resources when safe, never retry as loose, promote to Elected or synthesize Joined. |

## Settlement has two owners

In `odin/cmd/noko-app/generation_darwin.odin`, `generation_finish_on`
requires an acknowledged healthy nonterminal host, correct guard state,
bounded final observation and Stop handling. Attached skips
`generation_join`. Send at most one bound Attached record, complete the
Stop checks and close through `settle_generation` and `generation_close`.
Failure returns failure. A retained NOT_STOPPED owner skips finish and
close entirely. Only the clean elected branch calls the app's Clean join.
Closing frees the host including the guard. No later app callback can
reconcile it. The v1 terminal in `generation_wire_darwin.odin` carries
48 binding bytes and 32 token bytes. Preserve [the frame](../../tests/desktop_delivery/managed/launch-frame.md),
EOF, deadline and exit rules. Parent and spawned-child PID/birth checks
remain mandatory and identify different roles.

In `odin/cmd/noko-desktop-delivery/offline_launcher.py`,
`OfflineRun._finish_product` checks physical join separately. Unconfirmed
reap or group absence retains product, pins and fence. Attachment after
reap remains fenced even on exit zero. Missing acknowledgement, abnormal
exit, deadline, transport or cleanup failure cannot yield clean join.
Keep writes and relaunch blocked. The parent never imports the child guard.

### Correct the independent probe

`launcher_darwin.py::profile_unlocked(home_fd)` currently walks
`.noko/nokoapp/app.lock`. The real name is
`.noko/nokoapp/run/app.lock` from `odin/approot/open_darwin.odin`,
`open_run` and `open_lock(o.dir, APP_LOCK)`. The existing
`tests/desktop_delivery/managed/launcher_controls.py::protocol_fault`
holds only the former. A true confirmation plus a missing former name can
therefore miss a live real lock. The child veto cannot protect this path.

Keep the callable signature and both call sites (clean finish and
`OfflineRun.reconcile(*, expect, transaction, current, incumbent_released)`).
Under continuous exclusive run custody, walk the common private directories
from the pinned home descriptor. Independently probe both leaves, including
the private run directory for the real one. Missing one branch must never
skip the other. Preserve absence for legitimately unmaterialized names
under the existing no-other-writers assumption. A missing name alone
cannot attest process exit. Reject known replacement or loss of continuity.
Use existing descriptor-relative `open_node` and `checked_node` checks,
same device, no following links, private 0700 directories, single-link
0600 regular files, nonblocking exclusive flock and post-lock named/open
recheck. Recheck directory identities through the pinned root. Keep both
acquired locks until checks finish, close all through the existing stack
and propagate errors. Never create, unlink, signal or wait out a contender.

Require literal true supplied from independent knowledge of release.
The launcher cannot validate that assertion as a process pair. An operator
without that knowledge must withhold it. Keep serialization, no in-flight
work, physical join, unresolved custody, exact retained selection and
Current, fresh native status, pending recovery acknowledgement and status
reread where required, profile probes, current roots and checked product
release before clearing the fence. A timeout or unknown result leaves
custody unresolved. Preserve the clean idle refusal. Exclusion depends on
the private run contract through the next operation. If independent release
or that exclusion cannot be established, no positive release is supported.

## Exact evidence for a retained guard

The callable surface already exists in `odin/desktopjobs/generation_darwin.odin`
and `generation_idle_darwin.odin`. Use the following calls only in the
owner of the same living guard. These are separate cuts, with the two
reconciliation calls representing alternative consumers.

```odin
jobs.generation_election(g, session, &after_open, election, pair)
jobs.generation_join(g, session, how, &final_observation)
jobs.generation_reconcile(g, &baseline.status, &before_status, &after_status, &review, exit)
jobs.generation_reconcile_idle(g, &baseline, &before, &recovered, &after, &review, exit)
```

* The optional fifth argument is `jobs.Generation_Process{pid, birth}`
  (i32, u64), zero by default. Only Attached stores it. The guard trusts
  its caller. A positive path requires independent provenance tying the
  live PID to the **same responding owner**, root, lock, stamp and
  incarnation for this attempt before temporary owner cleanup. A trusted
  harness may own a known incumbent child and compare that child's elected
  facts with the confirmed exchange under exclusive fixture custody.
  Verify the kernel process sample while bound, PID greater than one,
  matching euid and exact nonzero start time. Reject ambiguity, stale or
  changed samples. A live unrelated PID plus a valid reply proves nothing.
  No such general mapping is available in production today.
* For a future caller with that evidence, freeze the pair by value at
  election. After physical join separately observe departure using
  `odin/workerhost/desktop_job_darwin.odin::desktop_gone(pair.pid, pair.birth)`.
  An observed different valid birth proves reuse, or a failed birth query
  needs independent ESRCH. Same birth, permission failure or ambiguous
  absence gives no release. Pass `jobs.Generation_Incumbent_Exit{pair, gone}`
  with the **original** pair even on reuse. Never pass a replacement birth.
  `desktop_birth` alone has no owner binding. Keep process IO outside guard
  locks and appservice independent of desktopjobs.
* Join requires the matching session in Stopping. Not_Stopped stays
  Stopping and fenced. Clean requires actual join, acknowledgement,
  cleanup, clean observation and no loss, fence or attachment. All other
  completed joins including attached Clean become Joined_Fenced with
  Reconcile_Required.
* Both recovery APIs check custody first (Available or Joined_Fenced),
  then attached requires gone and exact valid stored identity. With zero
  stored, even a later valid pair fails Incumbent. Before join expect
  Custody. Nonattached skips only the incumbent test. Require measured
  drift or Joined_Fenced, independent reviewed receipt and clean after
  evidence. Preserve [idle evidence and fault order](managed-replay-observations.md),
  including complete before and after inventory for idle recovery. Success
  returns Reconciled with the before fault, leaves old latches and pin,
  and grants no restart. Require fresh approval for the next session.

## Review and acceptance still required

`tests/desktop_delivery/managed/generation.qnt` already models phase 3
Attached, finish and reconciliation. Map unknown departure to
`incumbentGone = false`. Only independently established release can supply
true. The extra lock probe refines evidence for existing decisions.
No new transition, trace field, record layout or model relaxation is
proposed. The model does not establish OS identity or file traversal.
Any requirement for automatic positive recovery from an unknown incumbent
needs separate reviewed evidence acquisition and retention across exit
before implementation. Do not infer it from an acknowledgement.

Coordinator controls, all pending:

1. Retain the owner observation and replay gates, rotated challenge,
   stale echo, chain change, pre/post-submit takeover, expiry and close
   faults. Exercise real offscreen attachment with isolated synthetic
   home, early denial, election drift, authenticated Stop, loss and
   NOT_STOPPED. Check effects, descriptor custody and original budgets.
   The injected pair in `odin/cmd/noko-app/custody_darwin_test.odin`
   exercises settlement only.
2. In launcher controls keep the existing lock fixture. Add real lock
   held with legacy absent, legacy held with real absent, both present,
   unsafe or replaced run/leaf, contention with true confirmation, false
   confirmation with free locks, and release followed by exact review.
   Exercise clean finish and reconciliation independently, including
   joined child with incumbent still alive, stale receipt and failed
   cleanup. Require blocked launch and writes until success. A mutant
   skipping either probe must fail.
3. Exercise both guard APIs with omitted, zero, wrong PID, wrong birth,
   matching live and matching independently gone pairs, before join and
   after fenced join, plus bad review and after drift. Require unchanged
   state on denial. Retain the positive pair case in
   `odin/desktopjobs/generation_darwin_test.odin`, idle replay, all bounds,
   `attached_denies_jobs_run`, `omit_reconcile_incumbent` and the independent
   `generation_replay.py` controls. Keep full staged OfflineRun acceptance,
   safety, package, importer, sanitizer, exact-count, formal, replay and
   final integration gates. Record checked commit, terminal exit and
   complete log path for each execution. This document supplies no verdict.
