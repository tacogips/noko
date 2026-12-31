# Repeated physical reads after owner lock replacement

## Invariant and scope

Each enabled physical read samples the same submitted identity against
the world at that row. It preserves **all** of s, including the named
reply, even on Attached or Refused. It has its own single native attempt
and, only on an exact live echo, its immediate confirmation. A terminal
decision ends that attempt. No terminal native invocation can continue.
Only fixture custody spans physical observations. A logical read consumes
the projected reply and must finish the client loop. Neither kind of read
can renew the deadline, acquire service authority, submit work or change
a file.

Apply [owner fidelity](deskproof-owner-fidelity.md#client-boundary),
[observation](deskproof-owner-observation.md#client-owner_darwinodin-92135),
[private seams](deskproof-private-seams.md#owner) and
[retirement](deskproof-owner-retirement.md) under the approved
[failure cuts](deskproof-owner-failure-cuts.md). The next change belongs
to the private read driver. Preserve the original model, predicates,
public client and all fault guards. This design grants no execution or
acceptance authority.

## First divergence

The supplied copies under `.riela/incoming/` describe private schema 3
at 46f0167730474f63d4a3758e72ecb5c92bbfc21e. Use the complete pins in
`formal-owner-unaffected-review.json` and both process records. Preserve
each case's original trace, launch.bin, projection.bin, process.json,
companion.json and all four stream logs, including empty ones.

* `case-30/trace.itf.json`, SHA-256
  `560e3d46eb13f20fee790d246b78151ce585989fd708bd25332b561b9b544ceb`,
  is physical_prior_pin_run. Rows 0–3 initialize, elect 1, attach and
  publish. Rows 4–7 replace the lock, refuse election 2, acquire on
  independent probe and refuse election 2 again. Only prior READY remains
  among the records. No frozen client or read. Runner and companion
  exited 0, reaped, with Closed and reader EOF. This isolates the prior
  pin fence from the repeated read.
* `case-31/trace.itf.json`, SHA-256
  `7dd95a327c43dbbfc90df6397022297a9d1b71da4a1fbec459b70a0c73a91300`,
  is owner/named/physical_prior_records_run, 18 rows. Preserve
  `case-31/stderr.log` and `owneropen-run1.log` through stage rejection.
  Both processes exited 1, reaped without force. Companion diagnostics
  have complete logs, Remote, row 17 occurrence 1, client.native_cut,
  remoteError 0, cleanup count 0, no Closed or reader EOF. Keep the
  runner's clean-completion complaint. Runner stream EOF differs from
  protocol EOF. The copied outer log has no separate terminal status
  receipt. Never infer one from the traceback.

`tests/deskproof/replay/owner/replay_darwin.odin` read_remote_failure
accepts status 2 (Unavailable) or 3 (Failed) and retains the field and
error without distinguishing those statuses in this report. **None**
is the expected link error. The expected product result is **Refused**.
The error slot is literal zero in owner_send_failure. No syscall errno,
product result or completed row 17 follows from Remote.

### Original history and physical meaning

Read `tests/deskproof/owner.qnt` acquire, cut, read, physicalReadSafe
and lines 529–546 together. Indices are zero-based.

| Rows | Operation and required observation |
| --- | --- |
| 0–3 | physicalInit, lock(1) Elected, hostAttach(1), ready(1) Ready. Profile A, generation 1, epoch 1, lock 1, challenge 1. |
| 4–5 | freeze checks actual READY, observe and launch, pins independent client descriptions and holds open.lock. submit(0) publishes kind 2 with nonce 1 and the one actual deadline. |
| 6–8 | renameOpen, readProcess, consume with derived arg 1. Move and sync OPEN to PROCESS, read, retire and claim the original. |
| 9–12 | rotate(1) publishes challenge 2 and queues Pending. deliver(1) calls once and accepts. takeAck transfers and clears. publishAck(1) publishes the original request as kind 3, checks missing OPEN and releases selection. |
| 13 | Explicit submit(0) queues another kind 2 OPEN from the same submission, unchanged nonce and expiry, submittedAt 1. This fixture action is independent of read. |
| 14 | replaceLock drops and closes the owner, renames app.lock to deskproof-old.lock, opens and closes a fresh named lock and syncs. Retain old client pins and serialization. |
| 15 | lock(2) probes free, then runs real election. The prior private kind 1 READY matches the root but carries lock 1 against lock 2. Refuse before any retirement, name checks following retirement, identity transfer or epoch advance. Close candidate, prove free custody again. |
| 16–17 | read(2), read(1). Both require event(read, operand, priorRequest, Refused, absent), called false. The operand never replaces nonce 1 in last.input. |

At 14 through 17 require exactly priorRecordsState. The service stamp
projection retains epoch 1, profile 1, generation 1 and challenge 2 with
owner 0 and lock 2. Physical true, accepting, hostAttached, expired,
decoded, fault and retired false. Effective ready empty. PROCESS,
claimed, pending, accepted and ack absent. Disk READY still names owner 1,
epoch 1, lock 1, generation/profile 1, challenge 2. Frozen, wire and
reply project to the valid live challenge-1 priorRequest. submittedAt
stays 1. Compare actual private pins and complete 250-byte images by
kind, including the missing PROCESS and unchanged queued OPEN. Symbolic
equality does not make READY, OPEN and REPLY interchangeable.

In `odin/appservice/owner_election_darwin.odin` owner_open checks the
prior pins before retirement (375–414). In attach_attempt (69–211)
open_live precedes owner_chain. With live time, the pinned old descriptor
cannot match the new name in `owner_darwin.odin` owner_chain (50–60).
Require deadline true then chain false, **no client flock**, serial
validation, READY, submission, REPLY lookup, echo test or confirmation.
Separate custody probes still see the new app.lock free and open.lock
contended. Expiry would refuse even earlier. Unexpected elapsed time or
another chain failure cannot certify this specific fence. The retained
logs contain no per-call transcript establishing row 16's exact path.

### Why the second observation is missing

In `tests/deskproof/private/appservice/owner_steps_darwin.odin`,
owner_prepare_client (481–494) owns independent app, run and old lock
descriptions plus serialization in the history. owner_drop releases the
service only. owner_dispatch resets trial scratch, head and probe, leaving
client_terminal intact. To reach 17 the checkout had to compare and
checkpoint 16 as Refused. Thus owner_client_step (816–840) set
client_terminal true. Its first guard returns Unavailable/Client at 17
before even the fixture's REPLY read. This deterministic source deduction
explains the shared Remote diagnostic. No second native decision occurred.
The earlier guard also masks the same issue after Attached.

The public attach_owner opens open.lock once, starts unheld with empty
request, keeps held and request across continuations, sleeps 15 ms only
on continuation, returns immediately on terminal or confirmation and
closes once, recording close fault. Its five-second deadline begins in
the contended Open path. The staged submitted-client fixture binds its
deadline once at first submission unless already set by expiry. It does
not exercise public Open end to end. Keep the real clock, 5 s limit,
15 ms client and 25 ms service waits. The physical read guard is only
present reply. Logical read instead clears projected reply and compares
accepting, effective ready, binding, frozen equality and nonce. Preserve
logical wrong-nonce retries to actual refusal and all logical mismatches.

## Smallest proposed increment

1. Limit behavioral edits to Owner_History and owner_client_step in the
   staged file above. Scope the persistent terminal latch to logical
   reads only, preferably name it logical_client_terminal. Check it
   before logical work and set it on terminal logical completion only.
   Keep it across dispatch, submission and election, distinct from
   logical_read projection bookkeeping. Never clear a terminal flag to
   resume a call. Physical dispatch owns no persistent loop state.
2. Keep all prerequisites, the separate private REPLY sample for input,
   the local copy of h.submission with only nonce byte zero set to the
   explicit operand, and the original absolute expiry. Use the existing
   owner_probe_client once with fresh cut and local held=true backed by
   actual serialization. Preserve attach_attempt, release any won app
   flock with checked unlock, and immediately run attach_confirm only
   for returned echo. Discard locals at row end. Zero physical retries,
   no synthetic sleep, restart, second Open, re-pin, duplicate owner,
   new lock description, clock override or extra submit. Preserve logical
   retry storage and every terminal sample. Failed unlock, missing data,
   allocation or encoding failure stays terminal for the history.
3. Keep history as sole owner through owner_cleanup, including partial
   setup and abort. No copy of Desktop_Owner, retained borrowed frame,
   new allocation or thread. Close each owned FD once, check errors and
   live counts, release trial storage once. Keep the public adapter,
   production sources, package imports, link, stage, launch, schema,
   tooling, models and proofs unchanged. No new transition or exact
   algorithm is needed. Any later change to those contracts needs its
   own prior invariant or theorem and review.

### Independent observation boundary

Keep bound_rows request binding, exact before continuity, five witness
groups, verify_stop_files, catalog, election, poll, native event and
projection checks, six event and 19 state fields, safe_owner_observation
and checkpoint for each index. Group 5 in `wire_darwin.odin` decodes a
head and retries. Its client_terminal is a **row result**, distinct
from the staged latch. Require one fresh complete ordered head per read,
no duplicate or out-of-order slot, no physical retry, no client submission
or serial acquisition. Logical retries follow Waiting only and terminate.
Retain bounded MAX_BODY, reject overflow or missing trials without
truncation. The independent snapshot of REPLY used by verify_native_event
is required even when client site 508 is absent.

client_trial_agrees reconstructs branch order from reported flags. Equal
Refused outcomes alone cannot distinguish expired time, broken chain,
won flock, IO error and stale identity. For the physical read domain add
focused independent checks in `tests/deskproof/replay/owner/fixture_darwin.odin`
using prior Native_History before advancing it, alongside the existing
`wire_darwin.odin` checks. Require unchanged files, submission, original
deadline, serialized pin/contended custody and client directory continuity
from freeze. Retain those scalar witnesses in checkout history as needed.
Compare the complete original submission also on repeat submit. Bind
the following paths to measured custody, prior expiry, frozen lock,
named pin and independent snapshots, never the expected result.

| Condition in precedence order | Required physical head and outcome |
| --- | --- |
| Explicitly expired | 501 false only, Refused. Otherwise require 501 true. |
| Replaced pin | 502 false, Refused. Otherwise require intact chain. |
| Dead owner, same pin | 503 acquires, submitted nonce refuses, release and reprobe free. |
| Held owner | 503 actual contention, skip 504, 505 true, 506 reads kind 1. Missing or ineligible READY waits without lookup. |
| Eligible READY | Compare complete Desktop_Stamp and private incarnation. Stale refuses before lookup. Challenge alone may differ. |
| Bound | 508 reads kind 3. Wrong nonce waits without 509. Exact full echo requires 509 live, 510 private READY reread matching stamp and incarnation, 511 chain and 512 live to attach. |

Check reached images against named status, pins and bytes in both
directions. Preserve the native short circuits for unsafe records, errors,
elapsed time and confirmation drift in isolated tests. Do not accept them
as substitutes for a prescribed path. Keep both directions of
physicalReadSafe and every stronger safe implication.

The wire reports the client directory number, chain boolean, lock result,
contention and sampled records. It does not independently attest the
client lock FD's complete lifetime, inner failed chain comparison, unlock
syscall, actual local nonce on a pre-lookup refusal or freshness of two
byte-identical inner cuts. A request digest binds the exchange, it cannot
prove those internals. Require direct staged controls and source review
for these facts. Never claim identical bytes prove caching or fresh IO.
If independent on-wire proof of these details is required, leave it open
for separate read-only evidence and layout review. No silent extension.

## Tests required before acceptance

* Add a staged dispatch test beside deskproof_owner_split_drain_then_claim
  using a fresh private real home. Execute 0–17 exactly, snapshot before
  replacement and after every cut, compare original FD pins by fstat,
  old and new lock names, held serialization, both prior checks and zero
  retirements. Require two Observed refusals with separate 501/502 pairs,
  zero skipped suffix, unchanged records, service absence and clean
  cleanup. Demonstrate the old guard fails at 17. Keep separate original,
  through-failure and preimage artifacts (18/18/17, independently bound
  even for equal bytes) under a regression decision. Require the old
  first cut and successful preimage before crediting reproduction. Keep
  changed-build results separately. Never infer preimage exit from 31.
* Repeat after same-pin crash, expiry, published switch, A/B/A and
  successful retirement then expiry. Check distinct paths above for
  both nonces. Pair with current, unpublished switch and stop where
  Waiting then Attached is required. Probe again after Attached, reverse
  nonces, repeat equal operands, and interpose real expiry after a
  terminal observation to expose cached decisions. Check no leaked flock
  after each win. Preserve confirmation-tail, public takeover, failed
  close, logical terminal re-entry denial and wrong-nonce retry tests.
* In `tests/deskproof/replay/owner/owner_darwin_test.odin` extend the
  independent read table and emitted-layout controls. Mutate one fact
  at a time with fixed input, including same-result false deadline,
  wrong chain, non-contention error, skipped pin, spurious lookup,
  missing or duplicate head, physical retry, logical premature terminal,
  reordered confirmation, wrong second expiry, changed submission,
  serial pin, nonce, challenge, kind, file pin, bytes, event input,
  called, echo, request binding and before/after continuity. Require
  rejection at the intended field. Exercise independent product mutants
  for history-wide terminal suppression, renewed deadline, reused
  result, lost serialization, stale generation acceptance and early
  retirement. Keep existing per-field mutations and independent goldens.
  Compile failure, malformed input or timeout cannot kill a semantic mutant.

## Separate decision for the unchanged capture

The approval for proposal
`8d44db74629d0d6d913cb68714813d36a224678a0ca86c7936682e9837d2d825`
ended at 31. `owner_open.py` reconstructs the old 33 and appends only
after audit. Its finally capture excludes the failing process and its
post-loop checks cannot be assumed. Reusing observe would repeat work.
Require independent review of the stopped capture and failure first.
These counts use declaration lengths from [transport](deskproof-transport.md)
joined by identity to inventory order. Reconcile against sealed originals
before authorizing anything.

| Disjoint disposition | Histories | Rows |
| --- | ---: | ---: |
| Earlier sealed 0–11 | 12 | 119 |
| Failed 12, failed_rotation_run | 1 | 8 |
| Reported additional successes 13–15, 17–18, 20–23, 25–30 | 15 | 198 |
| Failed 31 | 1 | 18 |
| Untouched from the 33 | 17 | 222 |
| Negative-input quarantine | 2,006 | 122,064 |
| Total | 2,052 | 122,629 |

Keep negative ready or zero rotate, publishAck or shutdown anywhere
quarantined, including indices 16, 19, 24, 35, 41, 45 and both thousand
sample sets. These are opportunities, not evidence of reached faults.

Of the 17, hold **33 dead, 34 expired, 36 retired, 37 return, 39 switch**
(physical_read_*_run, 89 rows). Each contains a further read after a
terminal refusal, including the final pair after expiry in retired.
Also hold **47 replaced_lock_run** (logical acquire expects election
despite still-private mismatched READY) and **48 replay_challenge_run**
(logical consume preserves outstanding accepted while owner_rename_step
refuses that isolated cut and real poll drains first), 22 rows. These
are predictions only. Preserve both conflicts for separate decisions.

At most ten whole private originals (111 rows) remain candidates on
the unchanged build. Append `_run` to each name below.

| Index | Name | Rows |
| --- | --- | ---: |
| 32 | physical_read_current | 17 |
| 38 | physical_read_stop | 17 |
| 40 | physical_read_unpublished | 16 |
| 42 | physical_stopped_generation | 5 |
| 43 | physical_stopped_open | 9 |
| 44 | pre_submit_takeover | 11 |
| 46 | rejected_callback | 10 |
| 49 | stopped_pending | 10 |
| 50 | unattached_ready | 5 |
| 51 | wrong_nonce | 11 |

Require a fresh independently approved canonical proposal and explicit
allowlist. Bind the clean original revision, inventory 080084e1,
generation 1212269f, all predecessor approvals and captures including
the stopped attempt, both failure packets, exact runner and companion
images and build receipts, stage and every coordinator method by full
digest. Re-audit all 27 successes, distinct pins, complete streams,
terminal statuses and cleanup against immutable originals. Enumerate
every entry, index, length, digest, duplicate, explicit input and
exclusion reason. Independently confirm paths and bounds, including
logical retry capacity at 51. Quarantine any uncertain dependency.
Require separate review of a coordinator procedure capable of exactly
that selection. No tooling edit or permission is supplied here.

Run only authorized untouched whole histories in inventory order,
fresh isolated six-child cases, one disposable companion each. No
schedule metadata in requests, filtering rows, automatic retry or
substitution. Stop on first divergence, drift or incomplete evidence.
Seal successes and the failure separately with complete log paths and
terminal exits and require a new decision. Success requires N comparisons,
Close, request EOF, Closed(N,0,0), reply EOF, exact clean waits and
intact logs. Missing receipts remain open. Changed binaries require
fresh independently pinned replay and cannot inherit this permission.

## Gates retained

Carry forward every bound and control in failure cuts, including the
8/8/7 case-12 regression, historical ABA and public diagnostics, staged
election gap, failure and interval model obligations, Darwin qualification
and unresolved rename and unlink denials. Preserve Phase 1 before Phase 2,
all 52 directed histories (629 rows), both 1,000 × 60 starts seed 12345,
full current replay, exhaustive definedness and safety, state target and
separate Rust-first noAttach, noFence and noABA searches each 20,000 × 60
seed 42 plus historical negatives. Reuse only identical intact formal
evidence. Coordinator retains execution, search limits, scoped native
check/vet, fatal-memory tests, allocator failures, sanitizer, safety,
package, importer, check-mode, mutation and independent review gates.
Full suite once at final integration. This is source analysis only.
