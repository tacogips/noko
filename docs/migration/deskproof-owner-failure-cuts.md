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

## Proposed private write diagnostic only

**No verdict.** This amendment to 3ebac8cc addresses
`darwin-premove-fixture-feasibility-contradiction`. No adequate evidence
exists for selective Darwin namespace denial here. Withdraw the volume
proposal. Keep actual failed rename after successful temp IO and actual
failed private unlink as independent open obligations, including their
original operands, timing, independently authenticated single denial,
qualified EIO evidence, verified disarm and cleanup. Keep their guards.
No mount, install, service, privilege, namespace trick or product fault
hook. Nothing here authorizes execution or changes a public result.

**Invariant.** Only an isolated companion with exclusive control of its
process may temporarily restrict file growth. One reached eligible call
must account for the entire interval and exactly one failed extension of
its own new temp. No other writer or inheriting actor may exist. No
report, next operation or normal return before verified restoration.
An uncertain interval invalidates the case. The limit is process-wide,
neither FD-selective nor self-clearing after one write.

### What can be observed

In this checkout `odin/appservice/owner_darwin.odin` at 487, 556 and 700
calls the real kind 1 READY, kind 3 REPLY and kind 1 rotation publishers.
A false publish returns before READY reread or rotation enqueue and
propagates through ACK. Lines 300–352 separate failure from exit.
`owner_files_darwin.odin:258–345` draws 16 bytes, opens exclusively,
sets mode, writes, requires the entire image before checking and syncing,
closes even on short total and returns before destination lookup on
failure. Deferred retirement still runs. Lines 23–54 and 210–248 allow
a zero-length private temp, capture its named pin and perform real
unlink and directory sync. A zero **soft** RLIMIT_FSIZE could therefore
exercise the same false publication edge while leaving rename completely
unreached. It cannot fail the unlink in owner_exit.

The current evidence is insufficient. The loop at 291–298 discards the
write error after testing EINTR. Owner_Write and owner_put_write in
`tests/deskproof/private/appservice/owner_steps_darwin.odin` (61–80,
1296–1322) carry attempts and total but no immediate write errno or
open-file identity proving the cleanup match. Zero total, a probe on
another file, an ignored signal, later errno and a false move bit cannot
identify EFBIG. **As shipped, none of these cuts can be certified.**

For separate review only, require a read-only observation extension at
the existing observed specialization of publish_record_sample in
`odin/appservice/owner_files_darwin.odin`. Preserve one real write and
the original loop, bounds and branch decisions. On a negative return
take the same immediate errno once before any other call, use it for
the existing EINTR test and retain it with signed return, actual FD,
requested span, offset in image and attempt ordinal. Sample the open
FD by fstat after the failure before close, without gating IO or
changing the saved decision. Record observation failure separately.
Require reviewed equivalence with the untouched unobserved path.
Carry these facts and the restoration record through separately
reviewed, pinned private encoding and independent checkout decoding.
No silent layout extension, alias of another site's errno, new command
channel or staging exception. If source, schema or trust boundaries
exclude this evidence, retain Unavailable. This is a dependency outside
the consumer-only edit below.

### Darwin qualification before any arm

* `mise.toml:5` pins Odin dev-2026-12. The safety guide references
  macOS arm64. Neither supplies the exact executable or runtime audit.
  The case-12 process receipt references build digest
  `5a4e112ada39c665ecbd810d470cb3ce0dbd692be7bdf1dfc21b840f991305f8`,
  not its full dependency contents here. Require independent inspection
  of the exact compiler digest, staged manifest, flags (-o:none for
  checks), exported dependencies, runtime startup, TLS errno, crypto
  randomness, allocator, linked libraries, SDK, architecture, Darwin
  build and filesystem for each candidate binary. Validate actual
  rlim_t widths, infinity, saved hard-limit round trip, sigaction ABI,
  masks and EFBIG semantics. No guessed constants or assumption that
  this release honors zero or permits restoration. Block if unproved.
* `tests/deskproof/transport/stage.py:265–273,779–804` builds owner
  as a normal executable. Only approval gets the test-thread define.
  `transport/owner/main_darwin.odin` calls deskproof_serve directly.
  `owner_steps_darwin.odin:1660–1704` checks zero worker and wait budget,
  allocates before dispatch and serves synchronously. The takeover
  thread at 2277 belongs to a test. These facts do not prove one OS
  thread. Require both reviewed absence of asynchronous work throughout
  the reachable interval and live self thread enumeration immediately
  before and after, exactly the main thread, releasing inspection
  resources. Reject unknown runtime helpers, dispatch pools, concurrent
  service loops, callbacks, other writers, signal handlers with IO,
  fork/spawn/exec, instrumentation or sanitizer workers. Never arm in a
  test runner, parent, checkout verifier, shared process or another lane.
  Preserve sanitizer gates separately. Snapshots alone cannot exclude
  a transient actor.
* Keep six case children, isolated HOME and temporary paths, separate
  output, pinned binaries, NDPL 9, NDPP 12 to peer 9, pipes 10/11,
  lane 1 schema 3 starts 1/2 and one disposable process per history.
  Bind session, image, case, app/run, service FD, request digest,
  index, occurrence, explicit input, destination and preimage. Preserve
  real no-follow, flock, uid, mode, link, timestamp, identity, sync and
  close checks. No other actor may mutate the case.
  `transport/link/report_darwin.odin:73–91` and
  `session_darwin.odin:503–549` give the child regular log FDs 1/2
  and request default signals and empty mask. Logs are exposed to the
  limit too. Preallocate bounded records, audit even error paths for no
  printing, flushing, tracing, lazy file writes or panic, including
  crypto.rand_bytes and deferred cleanup. Keep abort diagnostics and
  transport replies outside. Require unchanged log pins and lengths
  across the interval and complete independent parent receipts.
  No redirection, suppressed errors, descriptor exhaustion or parent
  resource or signal changes.
* Require prior platform review of safe synchronous signal disposal,
  then independent qualification on fresh disposable matched twins on
  that exact stack, including Missing and Private targets, unarmed
  successful whole and split paths and normal writes after restoration.
  No deliberate default-signal trial, crash report, process-wide machine
  setting or destructive capability probe. Reject uncertain delivery,
  unexpected IO, unsupported ABI or unsafe recovery before attempting
  a history. A twin never supplies the row witness.

### Proposed interval and witness

1. Under retained selection outside state lock, qualify only the actual
   reached guards at owner_steps_darwin.odin:543, 717 or 635 in a
   separately admitted private diagnostic. Finish normal preparation,
   eligibility and disk snapshots first. No selection by expected
   state, history name, future row, environment or clock. Save verified
   getrlimit pair (positive current, restorable under unchanged max),
   full SIGXFSZ disposition, thread mask and pending set. Require default,
   unblocked and no pending SIGXFSZ. Install SIG_IGN with sigaction,
   verify previous and active dispositions and unchanged mask before
   lowering only rlim_cur to zero. Read back both limits. Never block
   alone or install an Odin handler. Require evidence that ignored
   SIGXFSZ is discarded with no delayed delivery on this Darwin build.
2. Execute exactly the original finish or publish once, including its
   normal defers. Restore immediately on every path, including partial
   setup, before reporting. Restore the exact soft value with identical
   hard limit while still ignoring SIGXFSZ, verify both, unchanged mask,
   no pending signal and no late source, then restore and verify the
   entire prior disposition and recheck mask and pending state. Do not
   discard preexisting signals. Check cleanup explicitly before returning
   results. Preserve actual poll failure handling under selection and
   every error. Setup refusal before IO stays 2, invalid observations
   after entry fail 3. If safe restoration cannot be confirmed, keep
   ignore in place where possible, terminate the disposable child by
   quiet nonzero _exit without normal reporting or unwinding into log
   writers. Parent records incomplete evidence, reaps and quarantines
   the case. Never resume or credit that row.
3. Require group 3 enclosing/write pairs 305/354, 317/366 or 309/378,
   exact target dir/name, kind and independently encoded 250 bytes.
   Require fresh `.app.tmp.` plus 32 lowercase hex digits, exclusive
   no-follow create in that directory with original flags, successful
   mode 0600, one write of 250 at initial offset zero returning -1
   with immediate EFBIG, total zero. No partial, retry, zero return or
   competing failure qualifies. Match private regular FD device/inode,
   uid, links one and size zero to named cleanup. Require no checked
   file site, file sync, destination lookup, rename operands, move entry
   or publication directory sync. Require successful close then nested
   cleanup at write+8 before false write completion, same directory,
   temp name and pin, Private, successful unlink and bounded successful
   directory sync. Require false enclosing result. Independently check
   ENOENT for that temp, no debris and unchanged destination (absence
   or identical pin, metadata and bytes), neighbors and lock custody
   from checkout. Directory metadata may reflect create and cleanup.
   Bind the receipt to the verified request hash in the first 32 reply
   bytes and matching projection digest. Reject missing, extra, replayed
   or out-of-order evidence. Never repair disk after unexpected effects.

Reject permission, ACL, immutable flag or ownership edits, races,
unsafe stand-ins, moving a name aside, changed operands, fake draws,
clocks, errno, callbacks or syscall substitution. Keep existing unsafe
name controls separate. No write diagnostic discharges a rename-specific
or unlink-specific assertion.

## Dispatch and normalized results

Use the existing ITF domains and one authenticated exchange per row.
`owner_request` receives only explicit operands. Consume, renameOpen and
readProcess derive the epoch locally. A negative target requests an
opportunity, never a result. Apply the same rules to every generated row.
“Arm” below specifies a required opportunity, never permission. The
write diagnostic ends before any namespace denial. Shutdown at line
590 remains guarded even after a witnessed ACK failure.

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

For the original namespace obligations only, limit the consumer edit to `tests/deskproof/private/appservice/owner_steps_darwin.odin`
and `tests/deskproof/replay/owner/{fixture_darwin,wire_darwin,replay_darwin,owner_darwin_test}.odin`.
Keep ordinary tests without a qualified fixture unavailable at the same
guards. Add qualified controls separately. No public adapter fallback,
stage, link, launcher, manifest, production or other lane edit in this
slice. Any future capability review and evidence pins belong to the
coordinator under separate review.

* Only after separate qualification of actual namespace denial, replace
  reached guards in owner_ready_step, owner_rotate_step, owner_drain
  and owner_shutdown. Remove the logical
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
  independently witnessed source pin to cleanup. Check the current request in bound_rows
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

For a separately qualified write failure, owner.qnt:59–72, 139–150
and 172–187 distinguish logical and physical starts. Keep all assertions
at 363–370, 413–418, 432–434, 460ff and 584ff. The case-12 operation
could supply a real private Refused observation, still a failed logical
comparison at 7. Likewise publication_run remains red at 5. Physical
failed READY (including election) and rotation could provide real
pre-publication observations, with all subsequent rows still required.
Physical ACK could supply only the publication evidence through 12
(13 rows), never the failed unlink at 13 in the 14-row original.
The read-retire failure has no applicable write cut. No shortened
history, alternate physical start or new diagnostic becomes a positive
by this proposal.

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

Model the interval separately before implementation. Use idle, saved,
ignored, limited, returned, limit restored, restored and terminal abort.
Track actual request generation, actor count, disposition, pending
signal, limits, extension attempts and reports. Model partial setup,
foreign access, duplicate requests, stale reuse, abort or death at every
phase and a second interval only after verified restoration. Refute
cross-case effects, duplicate hits, surviving restrictions on continuation,
premature reporting, late signals and competing writes. Unknown actors
block admission. A model cannot establish Darwin runtime behavior.
Retain separate single-consumption, revocation and independent operation
evidence requirements for any future namespace design.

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

Mutate saved and effective limits independently, changed hard limit,
wrong signal disposition, mask drift, pending signal, missing restoration,
extra actor, unexpected log growth, FD substitution, stale errno,
partial count, wrong span, missing close, cleanup pin and skipped sites.
Use evidence mutations and safe controls, never unsafe live signal
experiments. Require rejection of a write receipt as rename or unlink.

## Separate permission to continue observations

The expansion decision in `.riela/incoming/formal-owner-expand-review.json`
authorized stopping at first failure. `owner-rest1.log` ends in stage
rejection at attempt 12. That permission is spent. **Propose a new
independent review decision only for unaffected private observations.**
Require an explicit allowlist bound to the original 46f01677 revision,
complete inventory and generation hashes, trace digests, runner and
companion images and receipts, exact coordinator procedure, stage and
case isolation. No authority to change tooling or reinterpret its exit.
If it cannot select separate cases under those constraints, stop.

Reconcile the entire ordered manifest before scheduling. Keep indices
0–11 sealed and 12 failed. At most 2,039 untouched originals remain
(39 directed plus both sets of 1,000). Partition by explicit operations
and operands before launch, conservatively quarantine histories containing
negative READY, rotate(0), publishAck(0), shutdown(0), any other known
blocked prefix or uncertain dependency. Include all seven named failures
above in the retained regression ledger, especially failed_rotation_run.
Record every exclusion, duplicate digest, input index, length and reason.
No dropping a row, changing order within a history, substituting a
prefix, retrying the same failure or passing scheduling information to
the consumer. Run only individually approved whole histories in original
order in fresh cases. Stop at the first new failure or evidence drift,
seal all results and require another decision. Missing receipts stay
open. Counts must reconcile to the full inventory including exclusions.
This permission would supply partial evidence only. Fresh integrated
replay remains mandatory on changed inputs after independent acceptance.

## Phase order and exact bounds

Keep [deskproof](deskproof.md) Phase 1 before Phase 2. Preserve all
original 23 owner names, 14 initial physical additions and later
extensions. For every applicable model use the individual formal.py
sequence, check then Rust safe simulation, Rust directed discovery,
inventory check, exhaustive verification and required refutations.
Keep new models separate. No dependent Odin work before accepted design,
simulation, proofs and independent coordinator acceptance.

* Owner positives use the same step from init and physicalInit, each
  1,000 samples and 1,000 ITFs at depth 60 seed 12345, 61 rows each,
  61,000 rows per start. Require Rust `_run$` seed 12345, all 52 names
  and exact lengths in deskproof-transport.md (629 rows), total 2,052
  histories and 122,629 rows. Require Veil definedness and exhaustive
  safe from both starts. Prior 280,533 and 3,648,189 counts leave the
  state target open. Phase 2 requires fresh differential comparison of
  every row with the current integrated consumer.
* Require separate actual Rust-first noAttach, noFence and noABA
  violations from init, **each** 20,000 samples × 60 steps seed 42,
  plus every historical negative and additional scope at original
  bounds. Preserve owner.qnt:335–360 in full, including attach_run
  Attached, fence_run refusing epoch 1 at epoch 2 on the same lock
  and aba_run refusing live generation 1 at 3 on the same profile
  and epoch. Directed assertions and negative searches stay separate.
* Freeze `tests/deskproof/regressions/owner/receipt.baseline` with its
  inputs and logs, original Rust directed seed 12345 and the 91c35e60
  and e70b2738 s.wire triple above. Preserve public ready.native_cut
  triples under public inventory 20520a3f and generation 8359856d,
  runner only, fresh cases, no companion. Preserve the 9792d750 staged
  election gap at lock index 1 (two-row prefix, one-row preimage,
  no verdict inferred). Case 12 requires separate 8/8/7 artifacts
  under a regression decision, never an automatic retry. Retain
  independent first-failure prefixes and preimages for new cuts.

Coordinator retains exact tool, import, option, revision, fixture and
log keys. Retain the fewer-than-10,000 state
target including trace fields. Split by interface with shared witnesses
if needed, never truncate. Use the formal wrapper with Veil readiness,
verify for invariants and Rust-first refute for violations. Preserve the two-job limit, 180 s searches,
long jobs last, no identical retry on timeout, one isolated retry
after system kill. Missing engine, exit 3 or timeout 124 gives no verdict.
Only the coordinator may consider Java after native no verdict for one
named model with recorded reason and immediate teardown. Reuse only intact identical evidence.
Require fresh current replay, complete logs and terminal statuses, first
failure prefixes and preimages, N comparisons, Close, request EOF,
Closed(N,0,0), reply EOF and clean exact waits for success. Keep source
and mutation pins, markers, scoped check/vet, fatal memory, allocator,
sanitizer, safety, package, check-mode, importer and independent acceptance
gates. Full suite once at final integration. This document supplies no
execution verdict.
