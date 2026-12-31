# Darwin deskproof transport for one private history

## Invariant and scope

At row i the checkout has compared exactly the prefix [0,i). One live
companion owns the effects of that prefix. It can accept only operation i
for the same sealed history, and cannot advance until its actual observation
has been returned and the checkout permits the next operation. A suspended
call remains the owner across cuts. Closing, cancellation and stutter
cannot confer authority, publish a missing result or certify an unobserved
cut. Success requires all comparisons **and** completed readers, cleanup
and exact exits. This is a test protocol for the
[approved seams](deskproof-private-seams.md#exclusive-ownership-and-launch).
Their full tables, limits, controls, earlier designs and ownership apply.

Design only. No new production API, transition, proof, verified algorithm,
generator, discovery rule or edited harness. The supplied private-seams
review at a13281588cfe6c9aa7b7a6c910c24c256c151b9e covers boundaries only.
Its outstanding gates remain open. No execution evidence is claimed here.

## Smallest integration

D means tests/deskproof, P = D/private and R = D/replay. Reserve **new
test sources only** below D for the coordinator. Keep R/main_darwin.odin
and its six imports, argument checks, loop, diagnostics and exit codes.
Build the checkout front end once per frozen consumer. The coordinator
can invoke it with one trace per private process to avoid a mutable
registry. The existing multi-path interface stays valid for ordinary
calls. Never concatenate histories on one connection.

* D/transport/stage.py owns staging, launch records and evidence. Import
  the existing P/check.py helpers (production, digest, VET, check_modes,
  native_tests) without calling main or editing them. Use standard library
  file, hash and foreground subprocess operations. Input is an explicit
  reviewed inventory and pinned build inputs from the coordinator, never
  discovery from a directory. Output is one build receipt per lane and
  one process receipt per attempted history.
* D/transport/link/{frame,session}_darwin.odin form one test package
  `link`. Frame owns checked big-endian cursors, identity and envelope.
  Session owns descriptor setup, executable checks, deadline IO and wait.
  Use core only (bytes, crypto/sha2, mem, os, sys/posix, time and required
  Darwin bindings). No imports from a lane or product. Put shared negative
  controls in that package's frame_darwin_test.odin. Freeze this package
  and the launch record before lane work. It knows no operation tables.
* D/transport/{owner,handoff,custody}/main_darwin.odin are three tiny
  independent main packages. Copy the chosen file unchanged to
  work/odin/deskproof_entry/main_darwin.odin. It imports core:os and
  exactly one staged target below. Exit zero only on target.deskproof_serve()
  success. D/transport/approval/entry_darwin_test.odin instead goes beside
  the staged launcher main, package main, imports core:testing and calls
  deskproof_serve synchronously in its sole deskproof_session test.
  Build the test executable without running it at build time, select only
  that test, one test thread, fatal bad memory and native_tests.STATE_LOG.
  Require native_tests.exact for main.deskproof_session after exit.
  No second main, extra checkout product test or protocol on stdout.
* Separate D/transport/cut/main_darwin.odin imports ../../replay/approval,
  ../../../../odin/desktopdelivery and core parsing/posix/os. For unchanged
  R/approval/command_witness.py only, parse exactly RUN_FD B A C, checked
  nonnegative borrowed fd and three 32-hex:64-hex pins. Call
  approval.prepare_command_cut once, retaining private path and lease
  checks, exit according to its result. Preserve the 60 s bound and
  all command inputs, pins, refusals and recovery checks. No replay RPC.

| Lane | Checkout adds import link "../../transport/link" in R/lane | Only overlay from P → work/odin | Entry import | Overlay import of link |
| --- | --- | --- | --- | --- |
| owner | itf_darwin.odin, replay_darwin.odin | appservice/owner_steps_darwin.odin → appservice/ | ../appservice | ../../tests/deskproof/transport/link |
| handoff | itf_darwin.odin, replay_darwin.odin | desktopjobs/handoff_steps_darwin.odin → desktopjobs/ | ../desktopjobs | ../../tests/deskproof/transport/link |
| approval | wire_darwin.odin, replay_darwin.odin | launcher/approval_steps_darwin.odin → cmd/noko-desktop-delivery/ | same package | ../../../tests/deskproof/transport/link |
| custody | wire_darwin.odin, replay_darwin.odin | desktopdelivery/local/custody_steps_darwin.odin → desktopdelivery/local/ | ../desktopdelivery/local | ../../../tests/deskproof/transport/link |

Paths in staged files are relative to their **destination**. Keep existing
relative product imports, including local for deliverylocal. Each steps
file owns deskproof_serve, the matching private codec and all fixture
state for its lane. The checkout files above own input validation,
request encoding, observation decoding and ordered comparison using their
existing lane helpers. No steps import R, each other or a private test.
No forwarding private product calls through link. All other edits stay
in the [exclusive file table](deskproof-private-seams.md#exclusive-ownership-and-launch)
with their named editor. In particular overlap adds paired controls only
in R/overlap/overlap_darwin_test.odin. Install has no edits or companion.

### Exact staged set

Use P/check.py's private run layout and exclusions. Resolve the build root
before HOME, private run.XXXXXXXX, 077 umask, isolated TMPDIR/TMP/TEMP,
fresh HOME and XDG per history, telemetry off, offline fixtures. Keep
executables, evidence and traces in coordinator-owned .raven. Never
modify the original tree. For each build start with a fresh copy of
odin minus .raven, proofs, __pycache__, *.bin, *.pyc and *_test.odin.
Require exact equality with production(ROOT/odin). Copy
packaging/desktop/stage-info.plist.in at its relative path. Pin the
three work/{vendor,examples,tests} links to the original roots as in
P/check.py. Record links separately, forbid redirected imports or other
new links, and hash actual transitive inputs including linked files,
embedded assets, libraries, collection mappings and toolchain.

Use a sorted manifest of relative path, kind, link target where allowed,
mode, byte length and SHA-256 of complete contents. Include package
membership and compare exact sets including test files independently of
production(), which skips tests. For the staged target the only delta is
the selected table row plus its one entry. For jobs **first** build
sibling noko from the clean production copy plus only
P/desktopjobs/child/main_darwin.odin at odin/deskproof_child/main_darwin.odin
(imports ../desktopjobs). Keep that build separate so the child cannot
link the overlay. Pin its reviewed source and executable. Ordinary
P/check.py continues copying only its one fixture and building its own
child. Never copy steps into that run. No source rewriting.

Record source and destination maps, reviewed revisions, model and
transitive hashes, exact compiler, flags, mode, plist, fixture, helper,
entry, link, checkout runner, staged executable and child digests and
actual file pins. Compare against independent approved inputs before
copy, after copy, around build and before/after use. Reject additions,
omissions, collisions, changed pin or bytes and incomplete dependency
evidence. Keep generated output outside source sets. Bind the final build
receipt digest into the launch record (no self-hash). Keep original
P/check.py's complete inputs.json checks intact.

## Authority from inventory to final comparison

1. Coordinator verifies exact inventory membership and byte hashes against
   the generation receipt before dispatch. Each entry binds lane, model
   path/revision and SHA-256, ITF schema, start and initial operands,
   directed name or seed/start/sample index, generator options, full raw
   trace SHA-256 and length, row count, purpose, fixture, route and
   authorized waits. Bind negative entries separately to their parent,
   intended edit, occurrence and first failure. Reject missing, extra,
   duplicate identities and aliases. Identical random bytes at distinct
   authorized indices still require distinct executions.
2. Use a private, pre-opened read-only launch record at inherited fd 9
   in the coordinated checkout process. One record per history, exact
   EOF. The coordinator owns the private directory and supplies the
   reviewed values independently of ITF. Include inventory and entry
   hashes, fresh 32-byte invocation nonce, build receipt hash, pinned
   absolute runner and sibling names, pins and hashes, case root pin,
   lane/schema/start/count, trace size/hash and budget. Use frame scalar
   encodings below, in fixed order, length-prefixed bounded paths on the
   checkout side only. Hash the exact canonical record. Verify runner,
   record privacy, identity and inventory before any fixture. Use a
   distinct coordinated build definition (DESKPROOF_BOUND=true) at
   check_trace in the four adapters. Require exactly one path there
   and the record, even for a bound public control. Never probe for a
   missing fd to choose ordinary behavior. The coordinator accepts only
   the pinned bound build for these lanes. Ordinary builds retain the
   synchronous tests and direct controls, with no private credit.
3. Keep check_trace(path, allocator). Reuse read_trace and decode_rows,
   decode_trace, approval's check_bytes split before replay, and custody's
   decode_root and row checks. Hash the **same owned bytes** decoded.
   Enforce regular private pinned file, stable name and descriptor,
   size bounds before allocation, full read, one-byte EOF probe and
   successful close. Keep custody's 16 MiB and every existing limit.
   Require exact metadata, vars, unique decoded keys before map collapse,
   canonical integers and bigints, exact state indices and row count,
   field sets, tags, legal operands and history consistency through the
   last row before spawning. For frozen public consumers (install and
   overlap), coordinator preflight the same constraints and run their
   unchanged readers on private immutable copies, checking pins and
   hashes before and after. No credit if immutability cannot be ensured.
4. Route once at init by reviewed entry and validated start. Use the
   companion for every private history including abstract starts needing
   private calls. A public-only history stays public throughout. Replace
   handoff trace_start's basename exception in bound processing with the
   inventory identity. Only physical_independent_ticket_run gets (0,6).
   physicalInit uses (0,0), physicalSerialInit (2^56−2,0). Compare init
   against those inputs. Keep legacy 38 plus last, frozen 54 plus last
   and dispatched, and current plus four history fields distinct. Frozen
   violations stay in the historical negative route. No filename,
   environment, decoder fallback or comparison result grants authority.
5. Validate each executable by component walk, private parent, uid,
   exact mode, regular single-link executable, no symlink, matching
   named and open device/inode, full digest and stable metadata. Retain
   pins and recheck immediately at spawn and after. Use one foreground
   absolute spawn with explicit descriptor actions and closed defaults.
   No PATH, shell, trace argument, credential, expected data, future
   operation or inherited ambient capability. No competing writer to
   the private staging tree. If identity across exec is uncertain fail.
   Give the companion a separate read-only identity projection on fd 9
   prepared by the coordinator (passed to the runner on fd 12), containing
   just the constant frame identity below, expected executable and worker
   pins/hashes, case root pin and absolute budget. Runner checks the
   complete projection with positional reads, leaving offset zero.
   Companion verifies itself and
   projection before reading init. Bind both to the same launch digest.
   Never trust an identity learned only from the first request.

## One protocol, version 1

Use two dedicated one-way pipes (companion reads 10 and writes 11),
CLOEXEC after mapping, with all unused ends closed immediately. Keep
diagnostics on separate private log files. For approval only, the runner
is also the real foreground offline parent. Map the existing workspace,
install, parent socket, run, source and toolchain descriptors to 3..8
as applicable, avoiding dup collisions. Preserve the parent pid/uid,
SO_NOSIGPIPE, lease, 474-byte NOKODLV1 ticket, actual consume exchange
and five-second timeout. Service the parent socket in the runner's poll
loop while awaiting that row, using only the current authorized stimulus.
No helper launches the launcher again. Only the jobs writer may spawn the
sealed sibling worker, once for an accepted spawn, separately checked for
each later generation. Keep its real 3/4 and applicable 5/6 layout.
No protocol descriptors leak to it.

All integers big-endian, no padding or native struct copies. In order:

```
magic[4]="NDPF" version:u16=1 kind:u8 lane:u8 schema:u8 start:u8
rows:u32 index:u32 body_bytes:u32
nonce[32] launch_sha[32] inventory_sha[32] entry_sha[32]
model_sha[32] trace_sha[32] build_sha[32]
body[body_bytes] sha256(header || body)[32]
```

Kinds 1..4 = Request, Reply, Close, Closed. Lanes 1..4 = owner,
handoff, approval, custody. Schema 1 historical, 2 frozen handoff,
3 current, only admitted lane/schema combinations. Starts 1..4 = init,
physicalInit, physicalSerialInit, physicalStart(0,6). Constant identity
is every header field except kind, index and body_bytes. Require exact
equality to independent launch values on **both** sides, plus expected
direction, index and hash on every frame. The hash detects corruption.
Authority comes from the coordinator, pinned programs and exclusive pipes.
Bound header + body + trailer to 1,048,576 bytes, check by subtraction
before allocating. No truncation, extensions, unknown flags or negotiation.

* link.bind(path, bytes, lane, schema, start, rows) returns checked Plan
  or error. link.open(^Client, ^Plan, parent_fds) spawns once after
  preflight. link.exchange(^Client, index, request, deadline) returns
  one checked borrowed body or error. link.finish(^Client) closes and
  collects status. link.abort(^Client) handles partial construction too.
  Stable owner, checked allocation, no copying live sessions. Clone
  anything retained beyond the next exchange or row arena reset.
* deskproof_serve() -> bool uses link.accept(^Server, lane),
  link.next(^Server) and link.reply(^Server, body). Link owns the cursor
  and outstanding index. The lane owns a single fixture. A hook may
  finish the current reply and call next inline while its original
  operation is suspended. Transfer that cursor back on return without
  another read or duplicate reply. Never run another poller. The runner
  sends the next request only after comparison and independent checkpoint
  reads. Reject unsolicited bytes, skipped or repeated indices, pipelining,
  stale frames, malformed sizes and any partial EOF.
* Exactly N request/reply pairs indexed 0..N−1 including init once.
  Request body = action:u8 (1 init, 2 dispatch, 3 stutter), op:u16,
  operands. Init and stutter use op zero and no operands. Dispatch uses
  the lane's positive op code. Owner always dispatches after init.
  Repeated dispatches execute again. Validate stutter against the legal
  terminal guard, retain last and unchanged state, zero effects, keep
  the call parked and independently update handoff's previous pair.
  No stutter inferred just from equal states.
* Close at N has empty body. Runner closes its write end. Server requires
  immediate clean request EOF, finishes cleanup, sends Closed at N
  (completed pairs:u32, cleanup error count:u32, live resources:u32,
  require N,0,0), closes output and exits. Require **reader completion**:
  exact frame consumption, zero buffered bytes, actual read returning
  EOF after Closed, checked close, and exactly one successful wait with
  normal status zero. HUP, readable, a parsed ack, process exit or a
  timeout alone never suffice. Drain through EOF even if exit comes
  first, wait even if EOF comes first. Finish diagnostics and test-state
  logs and verify singleton test completion separately. Abort on any
  error, including trailing bytes, nonzero exit or a leaked writer.

### Lane codecs

Use checked put/get for u8 booleans (0/1), u16 enum codes, u32 counts
and lengths, u64 quantities and signed two's-complement i64 where the
model permits negatives. Fixed digest arrays use all bytes. Lengths
precede exact bytes, collections precede ordered elements with checked
counts. Assign positive op and enum codes by one-based declaration order
in the frozen checkout lane types (owner fixture/ITF, handoff types,
approval and custody wire). For string alternatives use one-based byte
lexical order of that operation's finite reviewed vocabulary. Freeze
explicit mappings and golden bytes in lane controls, never cast native
ordinals. Decode the selected variant only, require exact end, reject
unknowns, duplicates, invalid combinations and invalid unused bits.
Keep model wire compatibility independent of this single transport version.

Reply body = request frame hash[32], action:u8, op:u16, status:u8
(1 observed, 2 unavailable, 3 failed). Failure carries first cut:u16,
error:i64 and cleanup count:u32 and terminates without comparison credit.
Observed carries actual before image, actual event, actual after image,
then ordered cut observations and cleanup errors. Before at init is
explicitly absent. Otherwise require continuity with the prior actual
image, explaining asynchronous changes by ordered real observations.
Use the lane model's declared record field order recursively for images
and events (s, last, plus dispatched and history where present). Keep
physical identifiers and raw evidence separate from symbolic projections.
For each required cut encode id:u16, occurrence:u32, attempted:u32,
completed:u32, native error:i64, then its typed payload. Count the list,
check the exact required order, multiplicity and absence of extras against
the operation and actual branch. Distinguish an observed zero from an
unavailable cut. Assign cut ids in the following lane-local group order,
with repeated callbacks in occurrence order. Use the indicated fields in
order, fixed model records for nested values and native pins
(device,inode,uid,mode), status, length and complete bytes for file
images. Missing, unsafe, short and IO error are distinct statuses.
Keep oversized objects local, independently open and compare full bytes
at the same stopped cut, carry pins, exact lengths and SHA-256. A hash
alone cannot replace a required byte comparison.

* **Owner** sends op and only its explicit argument (contender, attach
  flag, signed publish target, submit fault, rotation/delivery/publication
  flag, nonce, profile or shutdown flag). Consume uses the actual wire
  or physical retirement, never last.input or submittedAt as authority.
  Disambiguate generationBoundary by actual accepting/physical guards.
  Return (1) chain, app.lock and OPEN_LOCK probes, prior and new stamps,
  (2) ordered READY/PROCESS/REPLY retirements and OPEN image, (3) named
  and effective READY, submitted/claimed/pending/accepted/ack/reply
  images, rename/sync/read/retire and challenge, (4) callback input,
  return and echo, (5) client clock, lock, both READY samples, lookup,
  nonce and decision. Preserve the 5 s Open and 15/25 ms waits.
* **Handoff** narrows stimulus to actual action parameters. Send serial
  and offer key separately for exact take/invalidate, review Binding and
  mode, launch key and mode, peer, frame kind/key, persist cut, ack kind,
  receive key, issue fault, winner/key, stop key, loss/exit/reconcile
  kind or elapsed sample as appropriate. Derive ticket, frozen inputs
  and current ack from the live owner. Return (1) offer, hub, ticket,
  grant and selection, (2) slot, generation, pid/birth, clock brackets,
  deadline and Intent, (3) store lock, bytes and reservation, (4) ordered
  sync events, temp/named/saved images, errno and restoration, (5) ack
  hooks, queue, flush and receipt, (6) child callback phase/return,
  report, result bytes and exit evidence, (7) wait, signals, visible
  versus internal state, recovery and retirement. Keep 64 sync and 16
  ack maxima. Recompute exchange, expected and previous pair from history.
  Preserve the exact inline fault, twins and child completion requirements
  in [the first-sync design](deskproof-private-seams.md#handoff-at-the-first-file-sync).
* **Approval** sends preview verb, validateWire fault/vector/sample,
  acquire/consume/effect fault and sample, reply kind/sample, grant or
  clock sample, otherwise op alone. Use lengths 2,1,1 without padding.
  Return (1) actual peer, argv digest, ticket predicate and session pins,
  (2) raw sample, live clock, snapshot and grant checks separately,
  (3) actor, independent lease probes, acquisitions and releases,
  (4) attempt, transfer, reply and consume counts, (5) first effect,
  journal, receipt, inode changes, decision, primary, cleanup and
  publication. Keep symbolic predicate vectors separate from real commands.
* **Custody** sends reader kind and two Read vectors, malformed stamp,
  stage kind/evidence, store, create kind/vectors, version, install
  fixture, transaction, save kind and authority stimulus (−1 denotes
  denied), reopen codec or substitution kind. Derive publish phase,
  pending index, existence and permissions locally. Return (1) paired
  ACL/name/length/byte observations and full stamps, (2) seal and
  workspace/store/bundle/source/sibling pins, (3) creation sequence,
  placements, complete control/state/root/sibling/eight-member inventories,
  (4) canonical record bytes, independent codec, apply and both Status
  results, (5) pending/write/sync/close/rename/publication, (6) reopen,
  receipt, inverse, unlink, parent sync and completion save separately.

Bind every observation to its request, actual object and occurrence.
Check all init, last, state and history fields in checkout, using
independent opened pins and bytes where accessible. Never send expected
fields, raw credentials, paths or integer handles as row authority.
If a value is derived from a prior observation, compare it there.
If the trace omits a required discriminator and actual guards cannot
uniquely resolve it, stop with the precise ambiguity. No selection by
predicted outcome, subsequent row or retry on a second fixture.

## Deadlines and failures

Use absolute CLOCK_MONOTONIC ms, checked before arithmetic and after
each IO. Before launch record T and hard end
`T + 8000*(N+3) + sum(lifetime_ms+4000)` for launch, N interactions,
close and abort reserve. Sum only predeclared real deadline waits,
at most once per authorized generation, using the reviewed upper bound
for each. Do not disclose future rows to the companion. Cap every
ordinary exchange including write, reply, comparison and checkpoint
at its start + 8000 ms, including time in nested hooks. Bound close
through EOF, log completion and wait together at 8000 ms. Reserve the
last 8000 ms for failure containment. Use nonblocking bounded poll,
short IO loops, EINTR retry with remaining time, EPIPE handling and
SIGPIPE protection. No progress reset, unbounded blocking reader or
join. Use one synchronous reader per direction. If an existing helper
uses a reader thread, require explicit terminal status, EOF, wake and
join before freeing or accepting. A stuck reader fails the history.

Only an authorized real expiry wait may replace the ordinary interaction
deadline with the **original** deadline + 4000 ms, bounded by the outer
end. Anchor at the already observed slot_spawn record for the same
ticket, generation, pid and birth. Require bracketing wh.now_ms samples,
checked duration 1..86399000 ms plus 2000, actual wire and child deadline
equality, and a pre-expiry sample at the required cut. Preserve Reload's
2000 ms budget. No fresh relative wait on loss or retry. The 1000 ms
fixture yields 3000 ms. Real verify_elected ungranted literal jobs need
300000 + 2000 ms and up to 306000 ms from the original sample. Schedule
these separately in foreground replay. Keep P/check.py at 300 s per
ordinary invocation. Preserve 2000 ms handshake, 5 ms polling, 3000 ms
readiness, 8000 ms gate/timer and 4000 ms reap bounds. Release child
gates before a natural expiry. Keep approval raw ns samples separate.
Any earlier product limit still wins. Incompatible timing stays open.

Check the runner's deadline independently of the server. In particular
the runner must keep polling when a real job holds a synchronous hook.
The server may wait to that same deadline only after decoding the
current expiry request and validating the live record. Use the earlier
ordinary limit until then. The gate backstop cannot silently turn into
a long expiry wait. The outer supervisor must allow the entire recorded
budget, including cleanup, without applying a generic 300 s timeout.

On first error close request authority, wake blocked IO, release gates,
restore faults and stop new calls. Preserve the first difference and all
cleanup errors. For real jobs require the immutable complete report,
waitid NOWAIT with exact child and status, then the sole production reap
and reread as specified. Never infer completion from result existence.
Cancel, drain and reap owned workers before companion exit. Join before
free, close witnesses last, verify restored pins and clean only owned
scratch. The runner supervises the companion through cleanup and the
coordinator supervises the runner through terminal exit. At the hard
limit contain only still-proven owned processes, record forced termination
and reap direct children. Never signal after uncertain wait or claim a
grandchild reap from a parent exit. Unknown ownership, lost cleanup or
unconfirmed reader/worker completion blocks acceptance and reuse.

## Inventory and dependency order

The following are source-derived **required** lengths, including init.
Bind each vector position to the corresponding literal run name in
declaration order of D/<lane>.qnt at the reviewed digest, then look up
by name, never sort files to assign lengths. Expand .then recursively,
including physicalClaim's three actions, stutter and repeated dispatch.
.expect adds no row. Require independent generation receipts to agree
before replay. Counts in parentheses are files / rows.

```
owner (52 / 629)
14 11 11 10 11 8 9 11 6 8 10 11 12 10 11
7 7 12 5 10 11 10 10 12 19 14 11 9 10 12
5 11 11 14 5 13 13 10 14 22 17 17 18 16 8
18 16 16 17 21 18 17
handoff (69 / 1081)
29 16 16 22 19 20 9 8 16 10 17 22 19 19 12
7 7 7 8 7 6 3 15 9 18 18 18 20 22 22
22 22 22 22 22 11 10 20 38 8 5 16 15 8 6
12 12 12 13 14 12 13 14 14 14 15 16 17 17 16
18 25 24 24 26 25 10 13 17
overlap (11 / 103)
11 5 6 4 16 16 13 5 17 3 7
approval (39 / 204)
7 7 7 4 3 3 5 6 8 5 3 3 3 4 4
4 4 4 4 4 4 3 3 6 4 3 3 3 3 6
5 15 7 10 10 5 6 9 7
custody (25 / 293)
18 96 9 9 9 9 9 6 7 8 9 5 6 9 10
12 12 3 6 6 4 3 6 17 5
install (13 / 228)
35 34 18 17 21 21 19 4 9 10 20 18 2
```

That is **209 named / 2538 rows**, seed 12345. Require **12000 random /
732000 rows** separately, seed 12345, depth 60, exactly 1000 indices
0..999 × 61 rows per start. All six have init, all except install have
physicalInit, and only handoff adds physicalSerialInit. The independent
ticket case adds no random start. Keep negative, regression, short
prefix, tamper, historical and private marker inventories separate.
No aggregate offsets an absent file or wrong length.

1. Obtain independent approval, exact coordinator formal/proof and
   predecessor receipts. Freeze shared link and staging tests on dummy
   peers first. Cover wrong build, record, digest, start and nonce,
   reordered, replayed, short, oversized, trailing and dirty frames,
   fragmented IO, stuck reader, late EOF, exit-before-drain, missed
   deadline, bad close, child leak and allocation failure. Include
   deadline arithmetic for short and real-duration jobs. Exercise both
   actual jobs after the jobs predecessor freeze. Freeze each
   lane's operation and observation vectors with its own paired controls.
2. Keep P/appservice/generation_max_darwin_test.odin unchanged (2).
   Freeze reviewed Instances reader and 33-case fixture, then offline
   child and self-contained 31-case jobs fixture with every added subcase,
   then handoff. Freeze the diagnosed deliverylocal 27-case fixture
   before custody, including genuine absence. Serialize approval and
   custody integration on deliverylocal. Require exact singleton tests
   and markers and original 18/26 harness counts. No partial-log credit.
3. Each lane lands its own entry and paired overlay/adapter together
   after its dependencies, without editing shared link, main, another
   lane or a global registration table. Test each against its frozen
   baseline plus its delta. Separate staging directories and per-lane
   manifests exclude unrelated overlays. Preserve intact independent
   results, key evidence by actual dependencies. R/main imports all six,
   so a changed linked checkout executable **does** invalidate current
   replay against that binary. Rebind and replay the integrated consumer.
   Never transfer acceptance between commits or invalidate unchanged
   formal evidence solely for a test edit.
4. For every observation run the unmodified positive and a separately
   sealed single-field change at the intended occurrence with identical
   stimuli, mode, start and preimage. Require the exact differing field
   and row. Recompute transport checksums for semantic mutations. Test
   structural rejection before effects separately. Preserve all original
   controls and both minimized physical regression pairs. Retain full
   history, first failing prefix, last good preimage, hashes, row/file
   totals, complete log paths and terminal statuses per process.

### Scoped overlap addition and unresolved observations

Retain both recorded101 histories, original step 15 and suffix, and the
older 61-row control. Add **only** the separately bound unresolved
overlap init seed 12345 index 109 control to the failure ledger. Keep
the full 61 rows, prefix through step 12 (13 rows) and passing preimage
through 11 (12 rows) once retrieved and checked. This remains one of
the 1000 init inputs. The supplied deskrun8.log reports
run.abstract_native_correspondence Reserve versus Stale. Keep the
existing recorded109 test, same-next A→B, equal reloads, query/policy
Reserve, frozen writer Stale, unchanged bytes and fresh B control.
Never advance abstract Reserve on a rejected physical write. No new
positive name or revised invariant. The test-only addition can check
independent pinned directory observations at available callbacks.
session_directory currently uses lstat and the external cut runs only
before Start. Paired descriptor/name proof at reserved and before
Create needs separate scoped R/overlap/run_darwin.odin review.

Keep these gaps visible even when transport succeeds:

* Owner's submitted wire at aba_run 8 and the newer ready.native_cut
  failure at 3 stay distinct. Whole poll_owner and attach_owner cannot
  expose all ack, retirement, lookup, claim and rotation cuts.
* Handoff's released key, latched blocked state, public visibility,
  unsupported resend or queue failure, missing CLI/catalog preimages,
  inaccessible slot cuts and raw syscall attribution cannot be repaired
  by projection. Keep both 12-state corrections and old red words separate.
* Approval lacks session-wide sample monotonicity and an independent
  pre-effect clock veto. A real parent must have valid inputs at launch.
  A later row requiring different inherited resources or unavailable
  internal installer access remains blocked. Never mint an approving
  grant, replay on a new transaction or use a predicate as a command.
* Custody still requires actual tag 1 throughout occupied legacy cases.
  Preserve tag 2 mismatches, missing stage publication and intermediate
  save/unlink observations. A creation callback cannot prove later sync.

Report each missing cut as unavailable at its first row. Any behavior,
state or exact algorithm change requires independent invariant/model
or theorem-first review before implementation. The coordinator retains
all [cleanup and verification gates](deskproof-private-seams.md#cleanup-and-coordinator-gates),
including scoped native, importer, safety and current replay checks,
all old bounds and refutations, the unresolved state-count target and
one full suite at final integration. No commands to build, test or run
formal work are part of this design turn.
