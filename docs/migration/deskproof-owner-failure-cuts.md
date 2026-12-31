# Darwin owner publication and retirement failures

## Invariant and decision

A failed attempt to publish must never grant authority from an unpublished
image. A denied rename preserves the previous name, including absence.
A denied unlink preserves the private record. A poll returning false
latches fault, invalidates the live stamp, clears its mailboxes and signals
stop before releasing selection. No second turn, delivery, ack retry or
challenge advance follows that failure in this service. The lock remains
held through the separate exit. Exit records release independently of
prior fault. An already submitted client can still confirm an exact live
echo against the retained named identity under contention. Loss of service
authority does not erase disk evidence.

Keep this product behavior. Require real denial on the original operation
and compare the resulting state in full. Keep incompatible logical rows
red. Add independently checked histories for the product behavior. This
is a design for review at 466e4267, with the same owner sources as the
46f01677 capture. It extends [retirement](deskproof-owner-retirement.md)
under [observation](deskproof-owner-observation.md), [fidelity](deskproof-owner-fidelity.md),
[private scope](deskproof-private-seams.md#owner), [transport](deskproof-transport.md)
and [launch custody](deskproof-launch-abi.md). The scoped 05e94d11 review
left the stimulus open. Permission to expand the 46f01677 observations
did not approve a fixture or contract change.

## Evidence to preserve

Keep the coordinator's original sealed files and receipts. References here
are to supplied copies under `.riela/incoming/`. Do not stage them or
follow paths into another checkout. Bind `formal-owner-expand-review.json`,
`capture.json` and `owner-rest1.log` to inventory 080084e1, generation
1212269f, original capture c09b9480, runner 7c6fe4a8 and build receipt
5a4e112a using their complete recorded digests. Preserve the 12 reported
successful private observations in order, including process pins, launches,
projections, both processes and logs. These are aba, attach, bad_chain,
bad_profile, detached_accept, detached_rotation, expired_accept,
expired_delivery, expired_pending, expired_reply, expired_rotation and
expired_submit (each with suffix `_run`). The list of receipt references
alone cannot establish each exit.

`case-12/trace.itf.json` (SHA-256
`a62fcd433bde20cee8e2d7eb36ac2c6cb77525a1f8e3a6a1e34a1ae715d40bbe`)
is the eight-row original for `owner/named/failed_rotation_run`.
Keep it, the identical through-failure prefix and a separate seven-row
preimage with independent receipts. Only the original failure is supplied.
Keep launch.bin, projection.bin, process.json, companion.json, stdout.log,
stderr.log, companion.log and companion.stderr.log together under case-12.
Runner and companion each exited 1, reaped without force. The companion
reports Remote at zero-based 7, occurrence 1, rotation.publication, native
error 0, no Closed or reader EOF. Retain the runner cleanup complaint and
stage rejection even though companion cleanup count is zero. No syscall
failure or successful Close follows from this evidence.

| Index and input | Required native history before comparison |
| --- | --- |
| 0 init | Logical start, free checked lock, empty names and mailboxes, no owner. |
| 1 lock(1) | Real election, prior Missing, three retirement calls, transfer epoch 1 on lock 1, profile A generation 1. |
| 2 hostAttach(1) | Actual attachment, no implicit poll. |
| 3 ready(+1) | Changed stamp, first challenge, kind 1 publish, sync and matching reread. |
| 4 freeze | Observe and launch against that READY, retain client pins and serialization. |
| 5 submit(0) | Exact live kind 2 OPEN from frozen identity with real nonce and deadline, submittedAt 1. |
| 6 consume | Take, validate READY, empty drain, retire prior PROCESS, rename and sync OPEN, read and retire PROCESS, validate, retain exact claim and selection. Event arg 1 comes from submission. |
| 7 rotate(0) | Claim required. Draw into cache. The current staged guard returns Unavailable on a prepared draw before poll_rotate_finish. Remote is the checkout rendering of this cut. |

Keep the historical 91c35e60 ABA receipt and e70b2738 probe, 10/9/8
original, prefix and preimage with exits 1/1/0 at the old wire loss at 8.
Keep the former staged election gap and nine public diagnostics separately
(aba_run, sim/1, physicalInit/0 at 3, 9, 19, full/prefix/preimage lengths
10/4/3, 61/10/9, 61/20/19, exits 1/1/0 per triple). Private ABA retains
the original OPEN through generation 3 at 8 and refuses it at 9. Never
replace any of these with a changed binary's result.

## One real namespace denial per reached cut

Use two operations only. Deny same-directory rename of the freshly closed
private publication temp to the selected target, or deny unlink of the
checked private READY at exit. Both must fail before mutation. The minimum
environment is an isolated Darwin test filesystem with one-shot operation
denial on the case volume. Ordinary scratch storage has no demonstrated
such facility here. Treat provision and qualification as a separate
blocking dependency. No installation, mount, new privilege, external
service, shared host change or production fault hook is authorized.

A concrete fixture contract for that environment follows. Use a
reviewed, pinned pass-through test volume implementation that can reject at its actual
rename/unlink dispatch before forwarding any mutation. Use a descriptor
control on the already pinned run directory with an independently readable
per-case operation journal. These are requirements on a test filesystem,
not claims that stock Darwin provides those controls. Require a separate
review of the actual interface, implementation, trust anchor and evidence
before connecting it. Without that review or any required capability keep
the current pre-call Unavailable and abort. Never probe support by
attempting the destructive product call.

1. Qualify on disposable twins under the resolved private build root.
   Pin filesystem type, version, configuration, volume identity and case
   ancestry independently in stage evidence. Require real Darwin no-follow,
   descriptor-relative operations, atomic replacement, independent flock
   descriptions, stable identity, uid, mode, links, size, ctime/mtime,
   readback, fsync and close semantics through the normal production path.
   Compare unarmed successful whole and split runs with ordinary storage.
   Demonstrate armed Missing and Private destinations, successful cleanup,
   failed private unlink, then successful unrestricted operations on fresh
   twins. Reject caching, emulated successes or different lock behavior.
2. Keep the six private case children, isolated HOME and temporary paths,
   separate output, pinned images, NDPL 9, NDPP 12 to peer 9, pipes 10/11,
   lane 1 schema 3 starts 1/2, zero worker and wait budget. Only the bound
   owner companion may arm under the current validated request. Bind the
   control to kernel-verified process lifetime and image, volume, case,
   app/run and service directory pins, sealed session, request digest,
   index, occurrence, operation and exact destination with expected inode
   or proved absence. Require exclusive registration and fresh single-use
   generation. Checkout has independent read-only verification under its
   pinned run FD. No environment flag, pathname marker, PID alone, log
   text, signal, expected state, trace name, future row or second command
   channel can select or certify a fault.
3. Arm synchronously just before the existing finish/publish/exit call,
   after the guards below, outside state lock. There is one writer under
   selection. The random source name does not yet exist. Match the single
   newly created exclusive private regular file in that directory with
   exact `.app.tmp.` and 32 lower-case hex digits, same creator, completed
   write, sync and close. Bind its actual name and inode in the journal.
   Allow temp IO and all checks. Deny exactly the matching rename or the
   selected private unlink with a fixed qualified error (require EIO for
   this fixture). Atomically consume the rule before returning failure.
   Never deny temp retirement, election, refresh clear, OPEN or PROCESS.
   Keep all foreign operations outside the rule. Any interfering writer,
   extra candidate, wrong pin or lost custody invalidates the case.
4. Read back the consumed generation, exact operation, operands, pins,
   outcome and count through the trusted volume independently on both
   sides. Use the matching client/server projection digest and the
   request hash already verified in the first 32 reply bytes. Require one hit, zero residual rules and no mutation. Bind the
   receipt to the current request and native sites before checkpoint.
   Require no hit for skipped and positive sites. A mismatched, missing,
   stale or extra receipt fails even with plausible bytes. Disarm explicitly
   on every return including early failure, with automatic revocation on
   process death and coordinator verification on abort. Check disarm
   before another operation. Keep the poll failure path intact even on
   evidence error. Never undo an unexpected move or repair disk for replay.
   Preserve first failure plus every cleanup error. No rule survives into
   shutdown or a second election. ACK failure followed by retirement
   failure requires two separate arms.

For the volume implementer, put the one-shot decision inside the filesystem
operation while it owns the namespace serialization. Resolve the source
and destination there. Under that same exclusion compare the registered
tuple, consume it, append the denial to the protected journal and return
the native error without invoking backing rename or unlink. Pass unrelated
operations through unchanged. Keep the journal outside the visible case
tree. Reserve its bounded slot before arming. Reject an ambiguous or stale
registration before admitting the product call. Do not rely on a userspace
watcher racing a successful syscall. Keep production oblivious to the
volume type and to registrations.

Reject permission, ACL, immutable flag or ownership edits, exhaustion,
races, unsafe stand-ins, moving a name aside, changed operands, fake draws,
clocks, errno, callbacks or syscall substitution. Keep those existing
unsafe-name controls separate. A permanent process restriction cannot
prove disarm. If the volume cannot meet the contract the native gate stays
open. An independent environment proposal needs equivalent evidence.

## Dispatch and normalized results

Use the existing ITF domains and one authenticated exchange per row.
`owner_request` receives only explicit operands. Consume, renameOpen and
readProcess derive the epoch locally. A negative target requests an
opportunity, never a result. Apply the same rules to every generated row.

* **ready(-1/-2)** uses absolute holder identity. Idle and checked free
  custody without an owner, contention for the wrong holder, or a proven
  stopped/faulted service give Refused without refresh. Preserve names
  and service. For the live holder keep poll_prefix and attached stamp
  capture without transferring accepted. Changed zero clears cache and
  retires READY normally, unchanged zero skips, both refuse. Unchanged
  nonzero skips publication and requires the full private reread. Report
  Ready on equality even for negative input. Preserve a logical mismatch.
  Only changed nonzero with a successful actual draw and publish=true
  arms READY kind 1 before poll_ready_finish. Failure gives Refused,
  retains drawn cache and prior disk, skips reread. No ack or claim.
* **rotate(0)** requires Claimed under the same selection acquisition.
  Preserve request and old cache. Require a nonzero draw distinct from
  request.challenge with all other cache fields unchanged. Arm READY
  kind 1 before poll_rotate_finish. Failure gives Refused with that claim
  as input. No enqueue lock section, rotation_live, pending or callback.
  Consume the claim, retain the old published challenge symbol and the
  new private cache separately. Detach, expiry or stop after claim do
  not guard the write. On rotate(1) a successful write advances challenge
  even if the subsequent attachment, stopping, stamp or lifetime guard
  prevents Pending. Never force a skipped rotation from logical readiness.
* **publishAck(0)** requires Taken after the actual transfer and clear.
  Keep selection, captured stamp and local ack across rows. Run poll_ready
  normally first. A refresh failure cannot count for ACK. Require nonce,
  captured stamp equality, actual live expiry and !owner_stopping in that
  order with witnessed short circuits. An ineligible ack gives Refused,
  no write, no fault from the skip. Detach alone after transfer does not
  revoke this local. Only eligibility arms REPLY kind 3 before
  poll_ack_publish. Write exactly the transferred image. Failure gives
  Fault with that input, absent echo, unchanged prior REPLY, no OPEN
  check, no requeue. On success require Replied and exact echo. On skips
  and success preserve the normal Missing OPEN check or park Drained for
  queued OPEN. Logical reply has no failure operand.
* **shutdown(0)** requires an idle, stopped, unexited live owner with no
  retained poll obligation and intact private READY. Under separately
  acquired selection arm unlink only for owner_exit. Require chain true,
  Private, failed unlink, zero sync attempts, unchanged files, exited
  true, retired false, Fault and event arg **0** (currently hardcoded 1).
  Keep prior fault OR !released and actual service reason. Missing
  succeeds without unlink in production and cannot witness this denial.
  Broken chain, unsafe name and repeated exit cannot supply it. Keep
  incompatible histories open without a fabricated second exit.
  shutdown(1) never arms, including Missing success and successful
  retirement with prior fault.

Positive ready, rotation, ACK and shutdown never request denial. No other
input arms. In particular submit 0–3 vary only the original wire fields
(none, lock device, materialization, expiry 1), deliver(0) is callback
refusal, hostAttach(0) detaches and read(2) probes another nonce. Preserve
all lock, probe, generation, selection, crash, replacement, stop and real
expiry rules. An earlier false poll, invalid draw, reread failure or later
sync failure gets its actual handling and a distinct failing diagnosis.

On a false poll call owner_record_poll_failure once under selection.
Require owner_poll_failed to set fault, set_stamp({}) and signal the
actual service. Check the prior stamp, conditional mailbox clear on change,
unchanged attachment, stopping bit and cache, signal before and after
(including prior stop), empty live authority and accepting=false.
Preserve last selection, generation and incarnation. Release poll locals
and selection exactly once, return Idle. No exit until its own row.
Keep h.last_fault for drop separate from live fault. Distinguish a
fault-only false owner_close from failed FD closes and prove free custody
after release. Keep original deadlines, lock ordering and waits.

## Observer and checkout changes for separate review

Limit the consumer edit to `tests/deskproof/private/appservice/owner_steps_darwin.odin`
and `tests/deskproof/replay/owner/{fixture_darwin,wire_darwin,replay_darwin,owner_darwin_test}.odin`.
Keep ordinary tests without a qualified fixture unavailable at the same
guards. Add qualified controls separately. No public adapter fallback,
stage, link, launcher, manifest, production or other lane edit in this
slice. Environment provisioning and evidence pins belong to the
coordinator under separate review.

* Replace only reached guards in owner_ready_step, owner_rotate_step,
  owner_drain and owner_shutdown after qualification. Remove the logical
  suppression of a successful unchanged reread so the real discrepancy
  reaches compare. Preserve explicit arg, input, absent echo and called=false
  on failures. An observed product refusal/fault is status 1 with complete
  before, event, after and five groups. Unsupported remains 2 and invalid
  evidence 3, both terminal with first field, available error and cleanup.
  Never convert Remote into a product event.
* Require in group 3 the correct enclosing call, write and move sites
  respectively 305/354/360, 317/366/372 or 309/378/384. Bind operand FD
  to service, both rename operands, exact kind and 250 bytes independently
  encoded, temp mode, bounded complete writes, checked file, successful
  file sync and close, then destination status matching the preimage.
  Require entered and completed move returning false, zero publication
  directory sync, false write and enclosing return. Require nested
  cleanup at write+8 after move before write completion, same temp pin,
  Private, successful unlink and its own successful directory sync, then
  independent ENOENT. Retain the actual 32 retry and length+32 bounds.
  Exit requires 319 followed by 332/333/334 and absent 335. Check the
  recorded unlink errno. A visible move or unlink followed by failed
  sync remains visible and fails this classification.
* `owner_files_darwin.odin` currently records moved as a boolean, without
  rename errno. Use that native outcome and independently authenticated
  denial record, keep the errno source explicit. Never infer errno from
  false or read it after cleanup. If syscall errno itself is required,
  separately review observation-only immediate capture in publish_rename
  using existing moved.native_set/native_error, preserving the single
  log_renameat return and empty specialization. No production injection.
* In verify_poll_wire replace blanket rejection of negative ready writes
  and non-1 shutdown with the exact bidirectional predicates above.
  Require the same site-specific proof for rotation and ACK even when
  Refused or Fault already matches. Validate chronology, prior stage,
  predecessor eligibility, native_write/native_removal, skipped suffix,
  failure snapshots and release independently of event and projected
  state. Compare all neighbors, pins and bytes before and after through
  verify_stop_files, including app.lock and open.lock probes. Bind the
  journal source pin to cleanup. Check the current request in bound_rows
  before advancing history. Keep verify_native_event, verify_native_projection,
  all six event and 19 state fields, exact continuity and safe read table.
  No special casing by trace identity. Reject unexpected effects even if
  both producer and model would agree.

## Required histories and contract boundary

| Directed history | Zero-based observations |
| --- | --- |
| failed_rotation_run | 7 as above. Logical rotate(false) clears claim, ready and accepting but rotationFault requires physical. Actual fault must be true. Predict s.fault mismatch after real denial. |
| publication_run | 0 init, 1 elect 1, 2 Held for 2, 3 attach, 4 ready(+2) wrong holder Refused, 5 ready(-1) first publication denied. Logical writeFailed requires physical, leaving accepting true and fault false. Production gives false and true respectively. First predicted mismatch s.accepting. |
| physical_failed_ready_run | 3 denied first READY, Missing retained, 4 successful Missing retirement with fault latched. |
| physical_election_fault_run | 6 crash, 7 election removes prior READY, 8 attach, 9 ready(-2) denied against absence. Preserve frozen request and original OPEN pin, bytes and submittedAt 1 throughout. |
| physical_rotation_fault_run | 6–8 rename, read, retire and claim, 9 denied rotation retains challenge 1 READY, 10 successful retirement clears bytes with fault retained. |
| physical_ack_fault_run | 11 transfer, 12 denied REPLY, 13 separately denied READY unlink. Empty accepted, ack and REPLY, retained rotated READY. |
| physical_read_retire_fault_run | 13 stop, 14 denied unlink, 15 Contended, 16 wrong nonce Waiting, 17 exact Attached with both READY reads, chain, lifetime and unchanged REPLY. Pair with physical_read_retired_run. |

The first two conflicts follow from owner.qnt publish and rotate and
owner_darwin.odin owner_run, independent of the injected environment.
Both mismatch locations are predictions, not new replay results.
Also retain logical unchanged negative refresh, stopped claim, physical
shutdown(false) on Missing or repeated exit and any incompatible
interleavings as distinct counterexamples. Keep prior pin, drain,
generation, lock exhaustion and client lifetime conflicts open.

Use the five existing physical runs unchanged for native failure coverage.
For independent contract review add a companion Quint specification
`tests/deskproof/owner_failure.qnt` separately, leaving owner.qnt and
all original inputs untouched. Start from physicalInit. Add the precise
contended wrong-publisher then failed-current-publisher sequence of
publication_run, and the requested/renameOpen/readProcess/retireProcess
expansion of failed_rotation_run with a checkpoint before exit. Require
the same explicit inputs at corresponding cuts, unchanged earlier
observations and every original directed assertion, plus the stronger
fault, authority, named bytes and termination assertions above. Include
changed nonzero replacement, unchanged negative refresh, eligible and
skipped ACK, stop between claim and rotation, failed and successful exit
with and without prior fault. Record actual operations and operands in
last. Track poll phase, retained locals, exit-once, named versus cached
challenge, signal and denial occurrence independently. Prove the
invariant above and both directions of eligibility, including that an
unreached site consumes no denial. Refute mutants allowing acceptance
after failure, forgetting fault, losing retained bytes, publishing after
failed ACK, or treating missing retirement as a failed unlink.

If the fixture introduces a state machine, specify it separately before
implementation. At most one live registration belongs to a case and
generation. Only its matching operation can consume it, at most once.
Model idle, armed, consumed and revoked with abort or owner death from
every live phase, concurrent foreign access, duplicate requests, stale
generation reuse and a second arm after verified teardown. Refute cross-case
denial, duplicate hits and surviving abort. Compare journal and namespace
effects in independent qualification runs.

Require independent review, simulation, exhaustive definedness and safety,
negative witnesses and directed replay with separately pinned discovery
and schema before dependent changes. Any new trace source needs separate
strict admission and consumer review. Never relabel the old metadata or
translate expected rows. A physical witness cannot discharge a failed
logical comparison. Keep the original full replay gate open pending an
independent contract decision. No exact arithmetic change or new Lean
algorithm is proposed. Preserve all existing proofs.

## Independent controls and gates

Use fresh matched unarmed twins and independent checkout byte mutations
with fixed inputs. Mutate arm identity, occurrence, operation, absence,
source and destination, prior pin, error source, hit count and disarm
separately. Include stale cross-case receipts, unqualified storage, abort
before and after hit and leakage into the next successful operation.
Require no operation on unsupported setup. Mutate nested chronology,
attempt and completion, kind, each image and operand, eligibility,
wrong-site denial, lost temp cleanup, failed cleanup sync, post-move
sync presented as no move, false ACK echo, claim reuse, challenge,
mailboxes, fault, signal, stopping, retirement, later reads and custody.
Require independent product mutants on the existing mutation path and
independent observer/decoder goldens. A malformed packet, unrelated
failure, timeout or compile error cannot kill a semantic mutant. Preserve
every predecessor control and the minimized original regression separately.

Coordinator retains stage order and exact tool, import, option, revision,
fixture and log keys. Keep 52 directed histories / 629 rows, both 1,000
sample and 1,000 ITF Rust sets at depth 60 seed 12345 (2,052 histories /
122,629 rows total), original exhaustive starts and state target, all
noAttach/noFence/noABA and historical refutations at their full scopes
including 20,000 × 60 seed 42. Retain the fewer-than-10,000 state
target including trace fields. Split by interface with shared witnesses
if needed, never truncate. Use the formal wrapper with Veil readiness,
verify for invariants and Rust-first refute for violations. Preserve the two-job limit, 180 s searches,
no-verdict and isolated retry rules. Reuse only intact identical evidence.
Require fresh current replay, complete logs and terminal statuses, first
failure prefixes and preimages, N comparisons, Close, request EOF,
Closed(N,0,0), reply EOF and clean exact waits for success. Keep source
and mutation pins, markers, scoped check/vet, fatal memory, allocator,
sanitizer, safety, package, check-mode, importer and independent acceptance
gates. Full suite once at final integration. This document supplies no
execution verdict.
