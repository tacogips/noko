# X submission lock evidence and trace binding

**Invariant.** Under stable custody of one private directory and one persistent
submission name, only one validated open file description may hold submission
at a time. Only a fresh authorized holder with the durable related Claim may
send, at most once per approval. A verified reader may recover the receipt
without acquiring send rights or live selection. Refusal, cleanup uncertainty
and missing evidence cannot certify success. The healthy pair still requires
exactly one live winner, one accepted request and one matching durable receipt.

This supplements the approved [lock open amendment](socialnative-x-lock-open.md),
[race observations](socialnative-x-race-observations.md) and
[model mapping](../../tests/socialproof/xlock/README.md). It resolves the
earlier witness proposal against the independent oracle at `edce1716`.
The existing digest-bound grammar version satisfies the amendment.
The journey wire stays at version 1.

## Status and scope

The pre-Odin review, simulation and model-checking steps have taken place.
The isolated production change is being staged separately. The coordinator
records 33 directed runs, simulation and 20 negative controls
(`xsubmission2.log`, `xmut1.log`, `xmut2.log` in the supplied evidence).
Both searches for `safe` ran and gave **no verdict**. Veil reached the
180 s limit at 180.009 s with interrupted teardown and no surviving owned
processes (`xveil1-step-timeout.json`, `xveil1-step.log`). The isolated
time-limited TLC fallback also timed out at the 180 s limit, exit −15,
cleanup complete and JVM closed (`xsubmission-tlc4.json`,
`xsubmission-tlc4.log`). Retain both input keys and original logs.
Do not repeat either timeout at the same limits. Positive verification
remains required for acceptance. No new prerequisite for staging follows
from this supplement. Existing model, Lean, replay and delivery gates stand.

The independent review at `edce1716` covers the five Python oracle and
test files only. The supplied `xex-abi1.log` (9 tests) and
`xex-oracle1.log` (22 tests) report OK. Those synthetic checks establish
decoder behavior only. Harness integration, physical Darwin evidence,
current consumer replay and fresh unrestricted acceptance remain open.
No synthetic control, model trace or helper result can accept the journey.

## Select the contract before launch

Use the trusted coordinator build record to associate the revision, inputs,
compiler, flags, audit setting and executable SHA-256 with exactly one
producer class and acquisition grammar. The parent retains this association
outside child-writable storage. Open the expected regular image no-follow,
hash the pinned fd and compare with that independent digest. Check identity
against the launch path before each exec and after reap, recheck the digest
and preserve custody throughout. Reject unknown, ambiguous or substituted
images and class or grammar mismatches before use. A digest copied from
a child header or computed from an arbitrary supplied path cannot authorize
a class. Neither a filename nor observed events choose the parser.

| Bound executable class | Acquisition grammar | Entry |
| --- | --- | --- |
| Historical journey | 1 | Existing single-open journey and frozen fixtures |
| Candidate journey | 2 | Existing native journey oracle, 951-byte records |
| Baseline lockprobe | 1 | Separate primitive reader for unchanged lock_private |
| Candidate lockprobe | 2 | Separate primitive reader for the reviewed submission entry |

All audited images use the existing `NXRAUD01` and little-endian u32 1.
Keep `HEADER.pack`, padding, `race_start`, driver mapping and unit header
constructor unchanged. Ordinary helpers have no mapping. Preserve
`race_events.md`, `race_abi_test.py`, `race_oracle_test.py`, every historical
entry, fixture and error expectation, inspector v1, journal, terminal and
report formats. No second magic, new wire field or parse fallback.

### Journey integration under tests/socialnative/x

At this revision `race_harness_io.py:RaceFiles` still omits the grammar
and therefore defaults to 1. Carry the checked journey selection into
root construction before launch. For each candidate writer and standalone
fault construct `Binding(role, nonce, invocation, digest, *identity, lock_grammar=2)`.
Retain 1 for historical pins. A child RaceFiles inherits its parent's
selection, digest, nonce and directory identity with a fresh invocation.
Compare the complete expected binding at dispatch and again at consumption,
including strict integer grammar, across both roles and every singleton.
The header authenticates no grammar by itself. Even two mutually consistent
bindings can be wrong for the image, especially on a path without a lock.

* In `race_harness.py` carry those same bindings through preparation,
  audit_input, reader capture and audit_reader. Use `audit_pair` with
  default `preexisting_submission=False` for the original pairs. Only a
  dedicated preserved preexisting-lock pair control may explicitly pass
  True with independently pinned initial inventory. Use `audit_fault`
  for all six singletons including the provisioned expiry and lock faults.
  Use `audit_status` for held and settled status and `reapply=True` for
  settled apply. Keep `check_reapply_evidence` on `decode_events(raw,
  capture.binding)` with the same checked selection. Preserve the separate
  role-1 reader area and counter and original inherited effects fd.
* Pass the actual per-role inherited descriptor numbers in
  `Fixture.directory_fd`. Keep `_Process` comparison against the decoded
  directory and the separate device/inode check. In
  `race_bridge_controls.py` preserve the selection through mutations and
  add a wrong-directory-fd negative with otherwise unchanged pins. Test
  swapped, mixed, downgraded or missing selections on pair, fault, reader
  and reapply paths, including no-lock cases, at the parent boundary.
  Reject changed magic, version, digest, roots or grammar independently.
* Reuse `decode_events`, `FileAudit.locks`, `_submission_opens`,
  `FileAccess.lock_opens`, `_submission_creation` and `_pair_edges` as
  reviewed. Keep `Prediction.submission_creator` separate from winner and
  live selection. Grammar 2 requires NativeEvidence. Never infer grammar
  from record size, flags, number of opens, cause or terminal.

Retain every other [ABI field](../../tests/socialnative/x/race_events.md),
domain, scalar width, zero, parent rule and multiplicity. Each writer has
a fresh exclusive 0600 single-link regular file, 192 + 2048 × 160 bytes,
and shares only the aligned eight-byte ticket counter for ordering.
Keep the 16 tracked descriptor slots, full-area rejection, operation bounds
and short-I/O budget. The extra open costs two slots inside the existing
64-slot lock allowance. Require zero initialization, nonzero common random
nonce, distinct invocation IDs, assigned roles 1/2, digest and directory
device/inode. Compare all bindings again after physical exit, cleanup,
callback join, seal, unmap and peer drain. Require complete publication,
paired synchronous scopes, no invalid flag, exact ticket accounting including
parent events and no unused operations. Evidence exhaustion fails evidence
without changing product execution.

## Primitive evidence boundary

Give the two audited lockprobe builds their own test-only reader in
`submission_witness.py`. Accept only a parent-held primitive binding
matching the build record, exact exec, trial, role, challenge transcript,
inherited descriptors and original sealed area. Compare those immutable
expectations before interpreting any slots. Use the corresponding audited
helper digest in the unchanged header. Keep ordinary observations in their
own class. No runtime switch on a journey binary, fake Apply scope, slot
rewriting or attempt to decode one class as another.

Use a closed primitive parent table independent of journey `PARENTS`.
Enforce the same v1 framing, scalar, publication, interval, synchronous
stack, ticket, descriptor and zero checks directly in the helper reader.
Only root 5(class 1) and its conditional transferred root 18 are legal.
Under 5 allow only 6, 8, 7, 13 and refusal 18. Under 6 or 7 allow only
9, 10, 11 and 12. Require the exact evaluated sequence below. Reject
everything else, including journey operations, a second root lock or
a release without transfer. Keep the journey decoder strict even for
invalid-directory diagnostics. A primitive result can supply only lock
facts. Neither a synthetic header nor an ordinary refusal proves a syscall.

## Submission grammar and first failure

The separately staged production change is limited to soceffects/execute_darwin.odin
`submission_lock` calling a narrow intentstore/files_darwin.odin entry
with its existing local NUL-terminated Leaf. Audit class recognition in
race_files_darwin.odin is insufficient to select behavior. Keep all six
callers and their release checks, all other lock_private users, resource
locks, reads and create_once unchanged. Share the real validation and
flock path. No retry, repair, chmod, precreation, waiting or unlink.

For journey grammar 2 consume exactly the reached class-1 code 5 directly under
40 after verified Preview and Missing apply Consumed. No submission scope
on status delegation or earlier refusal. For the primitive require one
root 5 class 1 and only its children plus the transferred root close if
held. Use journal.race_close in the audited helper and posix.close in
the ordinary helper. Give that parser its own parent table and require
only the evaluated sequence below, within 64 slots. Primitive baseline
replaces step 3 with exactly one 0x01000306 open, mode 0600, even on
EEXIST. Class 2 stays single-open in both journey grammars.
Never permit a root lock or root release in the journey.

1. Compare code 5 and **each** direct code 8 begin against the independent
   domain-1 commitment of `social-v1-` + 32 lowercase hex digits of the
   admitted intent + `-7`, exactly 44 bytes before NUL. Use Recipe and
   authenticated Preview for X, parent-supplied nonzero synthetic intent
   for the primitive. Require the actual inherited directory fd for that
   invocation and independent device/inode pin throughout.
2. First consume one complete code 6, descriptor ID zero. Require fstat 9,
   exact 040700 then effective uid (10 IDs 4,1), then extended ACL 11
   type 256. Only null/ENOENT means absent. A present ACL requires one
   checked free 12 and refusal. Stop at the first failed check. Directory
   failure ends 5 with −1 and no open. It is never a clean journey row.
3. Consume direct children in order, without changing FileAudit.open's
   singleton contract elsewhere. First 8 is RDWR|CREAT|EXCL|NOFOLLOW|
   NONBLOCK|CLOEXEC, 0x01000b06, 0600. Iff its end is −1/17 require
   exactly one later 8 on the identical borrow and name, 0x01000106,
   no mode argument (encoded zero). Capture errno immediately, preserve
   through tracing and hooks, encode zero on success. Review the actual
   variadic call since zero alone cannot prove omission. Every other
   failure including first ENOENT, or any failed lookup, ends 5 with −1.
   No validation, flock or close for a failed open. No third attempt.
4. Keep both attempts, with separate IDs. Only a successful 8 end owns
   its begin ID, raw fd at least 3, distinct from every live capability.
   Failed ends and all open begins have lifetime zero. Bind FileAccess
   to the effective open and retain the original exclusive interval too.
   On success consume one 7(fd,0), 9 and checks 1,2,3,4 for euid, one
   link, zero size, exact regular 0100600, then the same ACL rule.
   Compare actual values to fstat and independent inventory. Require the
   precise evaluated prefix, boolean summaries and no subsequent checks
   after failure. A failed fstat carries no metadata.
5. Only validated fds reach one 13(fd,6). A refused owned fd closes once inside
   5 before returning −1. Success returns that fd and transfers the sole
   18 to the enclosing scope after protected work, before Show. Require
   raw result/errno, matching parent, ID and number, no use after close
   begins and no overlapping reuse. Check close explicitly before returning.
   Keep _descriptors' successful-close requirement for acceptance.

Retain the raw ordered attempts, first failing operation with role, ticket,
site, actual predicate or errno, cleanup result and final cause separately.
Record expected EEXIST even on eventual success. It is a branch, as is
null ACL/2. For example 17 then 62 is lookup ELOOP, 17 then 2 is vanished
or lookup IO, 35 then failed close is cleanup uncertainty with the original
flock error retained. Never infer a cause from residual errno or U0.
A bounded diagnostic pass over structurally valid slots can retain these
facts when strict decoding rejects a close. It cannot issue a prediction.
No failed close retry, Busy credit or inferred release. Preserve earlier
errors through teardown and independent checks.

Keep the reviewed creation and pair edges. In the primitive graph likewise
use one point per syscall inside its begin/end interval for all constraints. Preserve ticket, program,
barrier, peer and record edges. With initially absent submission require
exactly one successful exclusive creation in a healthy grammar-2 pair even
with only one locker. Place creation before every competing exclusive
EEXIST, then its lookup. A refusal before lock entry creates nothing.
For preexisting grammar-2 controls require zero creations and the original pin.
Bind every successful safe open to the same final inspected inode and
empty bytes. A creator can lose flock. Busy requires −1/35 and clean
close with the flock point strictly inside the other successful hold.
For stale Missing place reacquisition after release and the winner's
Consumed creation before the loser's **record** EEXIST under 4. Preserve
the separate Missing read. Reject cycles, ambiguous causes, split identity,
unexplained files or missing witnesses. Overlapping returns alone establish
no order. A same-uid replacer defeats the custody premise and blocks use.

## Actual Darwin primitive experiment

Use a small separate Odin executable under tests/socialnative/x/lockprobe
and a foreground parent submission_witness.py. No CLI verb or alternate
implementation. Compile the operation choice into the helper, calling
intentstore.lock_private for comparison or the actual reviewed submission
entry for the candidate. Record platform and binary digests. Both use
the same checkout, filesystem, toolchain, umask and fixed trial list. The baseline exercises the retained old path,
without rebuilding or relabelling a historical X driver.

* Use fresh exclusive private trees per trial, clean synthetic HOME and
  temp variables, offline Seatbelt with no network or credential access.
  Separate evidence from the target. Pin from a trusted parent by component
  with directory/no-follow/close-on-exec, check exact owner, 0700 and no
  extended ACL, compare path and fd at setup, checkpoints and reap. Pass
  a read-only directory fd, never a lock fd. Check inherited access modes,
  object types, distinctness, sizes, links, ownership and pins before fd
  reuse is possible. The invalid-directory case uses a deliberately unsafe
  disposable child under the trusted root. Bind the mapping to that known
  target identity independently of the product check. Do not route this
  through driver.race_map, which would refuse before code 6, or relax it.
* Launch two independent execs with close_fds and an exact per-role
  pass_fds list. Use separate real pipes for commands and outcomes per
  role. Check S_IFIFO and direction by fstat and F_GETFL, reject aliases,
  regular files, preloaded grants, swapped ends and unbound capabilities.
  Keep the parent endpoint provenance even where pipe inode is zero.
  Use nonblocking bounded polling, SIGPIPE protection, checked short I/O
  and EINTR handling. Bind fixed frames to trial, invocation, role and
  stage. Use one fixed frame per message, at most 128 bytes, with a
  fresh per-stage challenge echoed by the child. Require exactly one
  readiness, start grant, outcome and finish
  grant per child, then checked cleanup acknowledgement and EOF. Reject
  early, wrong, duplicate, missing or trailing frames. Close unused ends
  immediately. Keep the existing six-second waits, ten-second child
  deadline and twenty-second outer ceiling without resetting on progress.
* For simultaneous pairs wait for both ready frames and independently
  confirm absence or the initial safe pin. Grant both starts without
  waiting for either outcome. Each calls once. Report held with actual
  fd and identity or refusal. Keep any holder alive until both outcomes
  and the parent probe. Independently open the inspected same inode
  RDWR without create, no-follow and nonblocking. Require real flock(6)
  −1/35 while held. Grant finish, require checked release, reap both,
  then acquire on the independent fd and check its close. Compare the
  entire inventory again. Require exactly one holder, one refusal and
  no protected effects. For safe pairs only the audited contender's own 13 and 18 plus
  opposing hold prove Busy. Ordinary −1 and the parent's 35 cannot.
* Ticket parent grants, outcomes, conflict and reacquisition on the same
  counter in audited trials. Ticket grants before sending and observations
  after receipt. Bracket each parent syscall with tickets and retain its
  actual operands, result and immediate error. Require both child call
  intervals inside their start/outcome bounds and the holder release
  after the conflict and finish grant. A simultaneous start alone proves
  no overlap of open calls. Match both original sealed ledgers against
  the independent protocol, pins, observations and exits. Preserve
  RaceFiles.read's counter bound (capacity × writers + 64). Ordinary runs
  retain their own real outcomes and parent syscalls only. Never splice
  streams. On any failure unblock or close both channels, drain bounded
  output, terminate stuck children, reap every started PID, join workers,
  check all closes and unmaps and compare live descriptor/child counts
  with baseline. Record timeouts and cleanup failures even after an
  earlier failure. Keep immutable evidence outside disposable trees.
  Each child owns its mapping through checked release and audit stop.
  Keep hook data and leaf storage live through the last synchronous use.
  Check allocations and partial setup, clear borrows before unmapping
  and report cleanup before returning.

Apply the holder and parent conflict requirements to safe pairs. In
refusal-only trials require zero holders and no probe that follows or
opens a suspect target. In audited safe trials require the contender's
own proved Busy. Retain baseline deviations as failed observations.
Never pool ordinary and audited outcomes to upgrade an observation.

Predeclare one simultaneous absent and one simultaneous safe-existing
pair per build as the minimum comparison, plus forced holder in each role
on both initial states and each refusal below. Keep any larger coordinator
budget fixed before launch. A forced holder reports success before the
contender starts. Never require reproduction in the baseline. Preserve
each mismatch, raw failure and nonreproduction separately. Any candidate
failure blocks. The incoming xlocklab1 51/52 absent open/2 and xlocklab2
48/48 exclusive pairs are diagnostics. Per xlocklab-note the latter's
second arm reused existing files. No causal or fresh-absence inference.

Add two isolated scheduled candidate controls in both orientations via
test-only synchronous hooks at the real call boundary, independent of slot
availability. Pause after exclusive success before validation, let the
lookup child acquire and retain, resume the creator and require real Busy.
Separately pause after saved EEXIST before lookup, verify the disposable
unheld fixture pin, unlink only that fixture, release and require lookup
ENOENT with final absence. Bind acknowledgement and grant between the
actual operations. Preserve errno, clear borrowed hooks before teardown.
Use audited controls for these internal pauses, leave ordinary production
and the unrestricted journey hook-free. Existing Exclusive_* barriers
are journal publication sites and cannot witness these gaps.

Use actual entries and independently verify the first failure in each
audited refusal. Preserve names, modes, bytes, links and targets. No
flock after failed validation, extra open, effect or mutation.

| Fixture | Required candidate observation |
| --- | --- |
| Symlink to protected sentinel | 17 then 62, no fd. Compare link text and sentinel independently. |
| Empty 0644 regular | 17, lookup success, mode check 4 fails. |
| Nonempty 0600 regular | Size check 3 fails before mode. |
| Two hard links | Link check 2 fails before size. Verify both names. |
| Real mkfifo 0600 at the canonical leaf | Verify S_IFIFO by no-follow stat. Require 17 and actual nonblocking lookup. For an opened empty one-link FIFO require type/mode failure 4 and checked close. An earlier kernel refusal remains that distinct observation and leaves the metadata case open. |
| Wrong-mode directory | Directory mode check 4 fails before uid, ACL or open. |

Never read FIFO payload or use the lock FIFO for synchronization. Use a
primitive-only no-follow inventory for special entries. Keep the journey
Inventory.snapshot rejection of unexpected types. Exercise ACL and uid
short-circuit, stat IO, arbitrary first errors, lookup IO and failed closes
with explicit parser negatives where real setup is unavailable. No claimed
live coverage from those tests.

## Preserve independent X acceptance

Leave probe.py, journeys.py, writer vectors, confinement, driver arguments,
synthetic clocks, request and output limits and x_race_report.py contracts
intact. For the original unrestricted sample submit both unchanged applies
before joining either, retain both futures in submission order on errors,
no barrier capability, no seed lock, retries, schedule selection or delay.
Require one authorized POST /2/tweets with exactly `{"text":"Hi"}`, one
peer acceptance, no other traffic, one selected `{"id":"81"}` frame,
and the authenticated Preview → Consumed → Action and Consumed → Claim 1
→ Complete Receipt 1 edges. Preserve Clock, key, unrelated entries and
any earlier Resource inode. No Resolution or successors. Keep independent
inspector pins, operands, inventory, raw frames, exits, stderr, confirmed
count, zero acknowledged bytes, durability and selection checks.

Retain race_bridge_admission.writer_account before and after under the
same pinned credentials/x chain. Require exact active xw policy, subject,
scopes, login, expiry, generation digest and create_post right 18.
Check 22/23 verb and (18,18,1,1), actual 25/26 coordinates, commitments,
27 liveness, 36 revalidation and 45 lease at their existing sites including
later writes and projection. For current-right only, require successful
empty-output pinned fixture replacement, verify_right_removed with
delete_post 21 only, same directories, new record inode and login,
generation +1, unchanged effects and independently reread replacement.
Only then may grant_absent accompany bind Conflict 10 and admission Denied,
header only, no shared effects or traffic. Reject a naked boolean, Conflict
alone, CLI grant alone, stale or swapped policy and missing later checks.

Flush independent prediction or insufficient-evidence failure before
interpreting terminals. Keep both literal historical predicates in
race_harness.historical, offending indices and journeys.py:271, singleton
take and independent write_wire even on audit failure. Require any Complete,
all Complete-or-Denied exactly as specified for the classified row, including
the recorded false result on proved Unknown overlaps. Preserve every
historical self-test and original failure. In particular keep safe4 and
attach1 extracts and hashes separate, any true/all false, wire body
untested and insufficient attribution. Keep xshape7 0000 and xgate2 as
distinct failed role-2 first-open ENOENT observations per the amendment.
The supplied xgate2.log records x-probe exit 1 and two failed checks,
without the raw slots. Never reconstruct them. xrace4 remains custody
ineligible. No relabelling, log rewriting, chmod recovery or replacement
by a later pass.

Keep all 18 scheduled controls in both orientations, all six faults,
held inspectors and status, traffic-free +301 operand-free status then
identical apply with receipt only, separate reader seals and independent
checks even after a failed pair. Keep the +299 nested TLS test separately.
Require a fresh exclusive owner-only 0600 report, no-follow, regular,
single link, complete newline-terminated JSONL within 1 MiB, exact stages
and multiplicities, matching binary and independent checker. Put extra
witnesses in separate private evidence. Use allowlisted scalar diagnostics,
commitments and digests. Never log argv, credentials, keys, confirmation,
raw records, response bodies, Authorization, paths from fixtures or raw
exceptions. Enforce FORBIDDEN and PROHIBITED across both channels,
reports and supplemental exports, including error paths. Require a leak
canary negative and reject malformed, truncated, duplicated or extra
output. Preserve unmodified bounded event bytes privately before temporary
tree removal. Compare sensitive observations in memory and export only
safe facts. No raw account snapshot in the retained bundle.

## Join to the independent consumer

Add a test-only mapper under tests/socialproof/xlock, separate from the
oracle and producer. Take the coordinator's original ITF and its input key,
trace name, digest, seed and bounds. Validate the complete typed initial
state, post-state count and each Input(op,actor,value,slot,wall,tick,ok).
Reject duplicate members, invalid ranges, unknown operations, skipped or
trailing rows. Use actual post-state input labels, never helper names
such as newLock. Predeclare a deterministic schedule and projection per
trace before running the consumer. Only fixture selection, actor, verb,
clock inputs, explicit control points and peer script can drive execution.
A recorded read value, errno, success, holder, cause, result or state
is an expectation, never an injected output.

1. Bind a fresh run manifest to trace digest, checked consumer revision
   and binary digest, profile, sample, nonce, intent/plan commitments,
   directory pin and ordered actor-to-invocation map. Include invocation
   generation for restart and standalone reader IDs. A singleton reader's
   local role 1 is mapped explicitly. Never swap actors after observing
   the winner. Record input step index and expected operation site, slot,
   occurrence and checkpoint. The child receives no expected state.
2. Independently capture the actual public X execute/apply/status or
   primitive run. Persist the original sealed streams, barrier and peer
   tickets, inspector and inventory commitments, terminal checks and
   component exits with digests. Derive a typed observation list from
   the validated operations and independent witnesses before comparing
   ITF state. A JSONL prediction, test name, passing assertion or final
   journal alone cannot reconstruct these observations.
3. Join by manifest, invocation, scope path, operation ID and interval,
   with record kind/ordinal and lifetime where applicable. Consume each
   event once, referencing earlier facts by ID. Require the requested
   order in the causal graph, including held prefixes and no extra effects.
   Distinct ticket maps need independent launch/reap or barrier edges.
   Do not sort concurrent syscalls by return or search for a passing
   permutation. Compare initialization and every projected post-step,
   including unchanged actors and inventory, creator, fd/hold, cause,
   consumer, records, sender, attempts, peer/reply and result fields as
   observable. Token 1 means the pinned actual inode, zero no ownership.
   Token 2 is a replacement negative. Never copy an unobservable field.
4. Emit per-step source IDs and compared fields, first divergence and
   missing evidence. Fail on mismatch or ambiguous join. Mark partial
   projections explicitly open for unmatched steps. A prefix ending with
   a live hold needs a real checkpoint before separately checked teardown.
   Never stitch different runs into a complete trace. Keep originals and
   failing seed for coordinator minimization. Reject changed trace, wrong
   invocation, role, occurrence, reused events, reordered cut, extra send,
   edited state or terminal and missing consumer evidence.

### Action map

| ITF input.op | Reusable native facts and boundary |
| --- | --- |
| init, fixture | Empty run ownership and independent preflight inventory. The four modeled slots exclude Preview and Clock. |
| enter, preview | Actual public invocation and 22/23, 39/24 and 40 for apply, 41 for status. Check 38 and domain commitments, authorization, readiness, verified Preview, predicates 1–7 or 11–12. Wrong confirmation is predicate 5 false. Delegated status has no new enter. |
| readApply, readStatus | Distinct kind-2 code 1 in 40 and 42 respectively, including real Missing, checks 8–10 or 13–14, Recover anchor where reached. Never reuse the first read. |
| readUnusedAction, readAction, scanLive, readClaim, readReceipt, statusReturn | Reopen 42 kinds 3,4,5, checks 15–24, phase liveness 27 between Action and Claim, separate Missing Resolution when outstanding, second Status authorization in 41 and Show 33. Verify read sync, close and directory sync before promoting bytes. |
| directory, exclusive, lookup, validate, flock, closeRejected, release | Exact 6, first/second 8, 7, 13, inner/outer 18 under the grammar above. Compare 5 summary and actual returned ownership. disappear needs the primitive parent's pinned unlink and lookup-gap tickets. |
| files, fresh, phaseAuth, wireAuth, send | Predicate 26 and four distinct 28 samples in order, last inside 32. Join to the actual phase and wire checks, 34–35 predicates, account and first-write gates. Use signed wall seconds and monotonic nanoseconds relative to sealed issuance, independently in [0,300 s). Dial alone is no send. Require actual entered flag, first-write point 35, wire match and peer. |
| beforeConsume, afterConsume, afterAction, afterClaim, beforeWire, afterWire, beforeReceipt, afterReceipt | Code 31 sites 0–7 in order, ordinal 0 for first three and 1 thereafter. A hold returns true. A stopping cut requires actual false. |
| actionAuth, publishAuth, returnAuth | Second Apply after cut 1, first Publish before cut 6, final Publish after cut 7. Preserve response authorization and match predicate 25 between afterWire and publishAuth. |
| resource, resourceClose | Class 2 single open, hold and checked release enclosing Action publication inside submission. |
| write, sync | Slots 0–3 map to kinds 2–5, ordinals 0,0,1,1. Split 2/4 at actual complete write, require 8, chmod, chunks, validation, 17,18,19 and 44 evaluated/skipped sequence. Distinguish exclusive Exists, partial bytes, full bytes and durability. Verify authenticated relationships independently. |
| observe | Peer request and response observations, exchange end 32, failure/status and subsequent response match and stored outcome. Evidence for matching can arrive later than the modeled reply. No inferred peer acceptance from Receipt. |
| nest, crash, hostCommit | Require synchronous parent callback entry/return and separate child observation, actual process death and fresh reopen, or independent host publication respectively. None follows from a clean pair report. |

Compare 33 and the raw terminal at the actual return boundary. Pending
internal results before release are distinct from public results. Keep
the exact category, phase, confirmation, durability and live selection.
The driver normally applies at issuance with real elapsed ticks. The model
often uses (299,299). Matching freshness classes support a labeled branch
projection only. Exact offsets need independent control and observation
at each gate. Never change journey clocks or count +301 as +300.

### Coverage ledger for the 33 directed names (suffix _run omitted)

| Names | Scope available after a fresh bound capture |
| --- | --- |
| busy, stale_missing, denied, unused_status | Before_Consume@0, stale-missing, wrong-confirmation and held standalone status respectively. Compare the actual prefix, including stale Consumed Exists. The held status schedule has an additional contender, so isolate that projection. |
| consumed_overlap, action_overlap, held_post, receipt_while_held | After_Consume@0, After_Action_Claim@0, peer-held and After_Receipt@1 provide corresponding reads. Check exact cut placement. A held callback has not returned yet. |
| settled_complete | Reuse verified reader facts. The trace orders +301 apply then status and adds hostCommit. Mandatory settlement runs status then apply. A distinct ordered run and host evidence remain necessary. |
| symlink_refusal, unsafe_refusal, invalid_directory, disappearance, reversed_creator_holder | X faults cover the first two. Primitive trials cover the lock portions including reversed ownership. A full reversed X run also needs both Missing reads and creator delay before flock with the other sender. Primitive trials supply no X admission or send. |
| nested_unknown | execution_tls_darwin_test.odin's synchronous +299 contender gives real exit/category and parent write count. Full nesting requires a separate callback-scoped witness of the child's own reads, lifetime, Busy and return before parent resume. No role 3 in the pair ABI. |
| expiry_at_boundary, wall_rollback, tick_rollback, status_right_lost | Need exact independent clock samples or a real final Status authorization loss after reads. Unused-expiry and current-right are different controls. |
| exclusive_enoent, lookup_io, flock_io, busy_close_io, claim_sync_io, receipt_resync, release_io | Need actual corresponding candidate failures and recovery where specified. Old ENOENT, parser mutants and successful reopen alone prove none. Never claim a definite fd drop on uncertain release. |
| crash_empty_lock, crash_claim, crash_after_send, partial_consumed | Need actual death/reap at the specified boundary, retained state and fresh invocation. An interrupted unsealed stream cannot pass as sealed. Use independent pre-death checkpoint evidence. Held writes and seeded truncation are distinct. |
| lost_reply, before_receipt_cut, after_receipt_cut | Require peer acceptance with actual lost response or real NOKO_X_DRIVER_CUT at Before_Receipt@1 or After_Receipt@1 and the specified reopen. Reuse driver cut plumbing, with separate fault observations. Normal matched success and a released hold cannot substitute. |

## Coordinator handoff within the existing gates

1. Type check changed packages and tests with the established vet flags.
   Reuse intact identical-input ABI and oracle evidence. Run affected checks and additive binding and
   primitive controls. Mutate copies only, both roles, each open dropped, duplicated, reordered
   or substituted, fallback on arbitrary errno, wrong masks/mode, parent,
   commitment, descriptor, pin, metadata prefix, grant, lifetime, cleanup,
   inode, tickets, creation edge, Busy and record EEXIST. Require specific
   rejection and keep every existing sensitivity control.
2. Build the tiny helper once per operation × audit setting with
   `odin build tests/socialnative/x/lockprobe -o:none -out:FILE`, using
   proposed helper-only `-define:X_LOCK_CANDIDATE=true` for candidate and
   `-define:NOKO_X_RACE_AUDIT=true` for mapped builds. The helper
   entry package and pinned digest distinguish its root semantics without a production ABI selector.
   These defines must never change product acquisition. Use separate
   output paths under the coordinator's private .raven run. Run the
   offline parent against all four paths and retain the trial matrix.
   This comparison needs no application or TLS build.
3. Reuse one current X driver built with tests/native_completion/social/x.sh
   flags and the existing unit selection. Run the scoped harness, framing,
   bridge, descriptor and TLS controls, full unchanged X probe and independent
   report check. Capture evidence during execution for the separate ITF
   join. Keep scoped replay failures and gaps visible independently.
4. Coordinator retains revision, exact commands, inputs, complete foreground
   log paths and terminal exits. Incomplete logs cannot pass. Keep safety,
   packages, importers, sanitizers, current replay, all formal gates,
   Instagram and PS-X1–5 open through their respective checks. Full suite
   once at final integration. This document records no new check result.
