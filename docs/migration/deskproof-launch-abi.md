# Deskproof launch ABI v1

Addendum to [Darwin deskproof transport](deskproof-transport.md). For one
approved entry, both programs must consume the same sealed identity before
effects. Only the checkout knows the trace and selects the route. A failed
bind, comparison, reader, wait or evidence check can never give credit.
This fixes the four freeze findings at 87cc819c. The frame protocol,
lane semantics, lifecycle, inventories, gates and outstanding failures stand.

One shared editor owns `tests/deskproof/transport/{stage.py,test_stage.py}`,
`link/{frame_darwin,session_darwin,frame_darwin_test}.odin` beneath that
directory and the isolated transport control sources below. Adapt Python to
the existing Odin readers. Keep shared descriptor and report helpers in
link, with no lane imports. Freeze together before disjoint lane edits.
[Exclusive ownership](deskproof-private-seams.md#exclusive-ownership-and-launch)
and the transport entry table still govern adapters, overlays and entries.
No lane edits shared code, replay main, private harness or another lane.

## Exact files

Concatenate left to right, unsigned big-endian, no padding. Quoted magic
is four literal ASCII bytes. D is 32 raw bytes, SHA-256 for hashes.
Subscripts below identify the object whose fields are encoded.

```
S       = version:u16=1 lane:u8 schema:u8 start:u8 rows:u32
H       = inventory:D entry:D model:D trace:D build:D
Pin     = device:u64 inode:u64 uid:u32 mode:u32
Path    = n:u32 bytes[n]
Short   = Pin sha256:D
Image   = Path Short
Budget  = started:u64 end:u64 wait_budget:u64

launch.bin     (checkout 9)
"NDPL" S nonce:D H Image_runner Image_companion Image_worker
Path_root Pin_root Path_trace Pin_trace trace_size:u64 Budget

projection.bin (checkout 12 -> companion 9)
"NDPP" S nonce:D SHA256(launch.bin):D H Short_companion Short_worker
Pin_root Budget
```

Launch length is 473 plus the five path byte counts. Projection is exactly
397 bytes. Exact EOF, maximum 8192 each. No flags, executable lengths,
extra trace hash, self-hash, trailer, alternate magic or fallback. Absent
Image is 60 zero bytes, absent Short 56 zero bytes. Reject partial absence.
Every present digest and the fresh per-attempt random nonce must be nonzero.
Launch SHA covers the entire file. Use that digest in the unchanged NDPF
identity. Projection must equal the launch projection byte for byte, omitting
all names, runner and trace metadata except trace hash. Derive executable
and root from running image and cwd in the peer, worker beside executable.

* Keep stage.File, private_dir, manifests and JSON pins permission-only.
  At the wire boundary verify actual file kind first, encode Darwin st_dev
  as its unsigned 32-bit bit pattern zero-extended to 64, st_ino and st_uid
  at the widths above and **full** unsigned 16-bit st_mode zero-extended
  to 32 (regular 0100000 or directory 0040000 plus exact permissions).
  Reject out-of-range values before conversion. Keep all sizes, kinds,
  names, pins, hashes, source and dependency checks in evidence.
* Use os.fsencode of canonical physical absolute paths, 2..1023 bytes
  including leading slash, excluding terminator. Reject NUL, empty, dot
  or dot-dot components, trailing slash, aliases, symlinks and overlong
  derived names. Zero length only for absent images. Walk by descriptor,
  compare name and open identity, real and effective uid equal owner,
  private 0700 immediate parents, single-link regular files, executable
  0500, sealed records and trace copy 0400. Check size before allocation,
  positive and below native max(int), worker at most 1 GiB, custody trace
  at most 16 MiB and all smaller reader limits. Check complete contents,
  EOF, stable size, link count, mode, mtime, ctime and pins around reads,
  spawn and use. Retain exclusive custody and check sync and close.
* H uses the approved Inventory digest, canonical History record digest,
  model file digest, exact approved trace digest and final private build
  receipt digest (bound public uses runner receipt). Preserve stage.canonical
  and Inventory.record including generation and sorted entries. Decode
  strictly lowercase 64-hex hashes once. Path_trace, Pin_trace and size
  identify the private copy actually decoded, equal in length and bytes
  to the inventory input. Never substitute its pin in the approved entry.
* Use floor CLOCK_MONOTONIC ms, 1..2^32−1 rows including init.
  wait_budget is zero except private handoff, where it sums duration_ms
  + 2000 + 4000 per reviewed real wait, distinct positive u64 generations,
  at most rows entries, duration 1..86399000. Check u64 arithmetic,
  wait_budget ≤ rows × 86405000 and end = started + 8000 × (rows + 3)
  + wait_budget. Require started ≤ now < end − 8000 at admission.
  Preserve the launch, exchange, comparison, close and abort limits and
  original live expiry anchors in [deadlines](deskproof-transport.md#deadlines-and-failures).
  A sum alone never authorizes a wait. For handoff make the exact canonical
  History.record bytes available to checkout as output/entry.json (0400,
  stage writes, pins and rechecks). Verify against entry digest before use,
  reject duplicate keys, check the wait list and sum, enforce the one-use
  ledger against actual generations. For frozen negatives bind source and
  status to the reviewed model path and generator options in that same
  entry, checked by the existing frozen validator. Keep this material out
  of the peer.

## Admission and calls

Apply the following complete bound matrix in History.validate, launch_bytes
and checkout admission. Reject booleans as integers. Link identity_valid
checks the selector domain, route restrictions apply before open.

| Lane | Schema | Starts | Route |
|---|---|---|---|
| owner 1, approval 3, custody 4 | current 3 | 1,2 | reviewed public or private |
| handoff 2 | historical 1 (legacy 38) | 1 | reviewed public or private |
| handoff 2 | frozen 2 (54 plus dispatched) | 1,2,3,4 | public historical negative only |
| handoff 2 | current 3 | 1,2,3,4 | reviewed public or private |

All other bound combinations fail. Keep historical approval and custody
direct controls in their original unbound readers. Never relabel them.
Install (current init) and overlap (current init or physicalInit) keep
unbound public preflight and neither fd. Start 1 init has (), 2 physicalInit
has () except handoff (0,0), 3 physicalSerialInit has (2^56−2,0), 4 has
(0,6) iff directed physical_independent_ticket_run. Preserve all existing
sample, negative, source/status and operand checks. Frozen violations have
no positive route. Missing independently pinned historical metadata blocks
that case.

Runner always present. Bound public has both optional images zero, fd 9
only, no projection or open. Private requires companion and projection,
and worker iff handoff, exactly the pinned sibling named noko. Determine
route from the sealed image combination matching the reviewed entry,
never fd availability. Reject unexpected inherited projection on public
at the stage pass_fds boundary. Reject frozen private, extra workers
and non-handoff waits on both sides of private launch.

* Keep stage.py import-only. Use Runner(executable, receipt, bound),
  BuildPlan and build_lane(plan, *, build_root, output, runner=None,
  child=None, checkout=ROOT) returning Build. Pass reviewed explicit
  recipe sources, dependencies, inputs and PREDECESSORS unchanged.
  Build jobs-child separately first without runner or child, then pass
  its Build only to handoff. Use a bound Runner for each of the four.
* Keep Inventory(entries, approved_sha, generation) and
  run_history(inventory, identity, *, runner, output, build_root, build=None,
  public_preflight=None, checkout=ROOT). Supply Build only for private,
  public_preflight(History, exact_bytes) returning True only for the two
  unbound lanes. Use a fresh output each time. Internal launch_bytes keeps
  its keywords plus required case_root (Path alongside case_pin), derives
  wait_budget from history.waits, checks end_ms and returns (bytes, bytes
  or None). No caller constructs records. Return the process record only
  on completion, raise on failure with failed receipt. Negative verdicts
  require separate matching of the intended first failure.
* Keep bound argv [runner, lane, trace.path]. Provide link.launch_identity()
  returning (Identity, Error) by checked positional fd 9 decode for start
  selection before full validation. Require equality including launch hash
  with the identity from bind on the same owned decoded bytes.
  Validate init independently. Provide link.launch_info(^Plan) returning
  (Identity, private: bool, root: Path, Pin, Error) by value after checking
  image combinations. Keep fd 9 through sealed_plan, checkout
  closes it on every path. Make fd 12 transfer explicit via a Client
  projection_consumed flag set exactly on successful projection validation when open
  assumes close responsibility. Caller closes any untransferred inherited
  fd once, including preflight failures. No probing a possibly reused slot.
  Preserve existing open and accept signatures and offset-zero pread.

## Layout, observations and completion

Stage owns output under checkout .raven, runner cwd, trace, records,
stdout.log, stderr.log and process.json. Resolve build_root before HOME.
Inside the per-history private workspace run.XXXXXXXX keep the existing
runner environment separate. Stage creates **run.XXXXXXXX/case** as
Path_root for bound launches and pins it separately from output. Create
and pin six direct 0700 children home, scratch, config, data, state, cache
before spawn. Companion cwd is case, HOME uses home, TMPDIR/TMP/TEMP use
scratch, XDG_CONFIG/DATA/STATE/CACHE_HOME use the corresponding children.
Preserve offline telemetry isolation, umask 077 and no ambient environment.
Recheck all names and pins through exit before removing owned scratch.
Never expose output as companion cwd. Keep evidence on failure and withhold
scratch cleanup/reuse if custody is unresolved.

Checkout owns Parent_Fds and its service lifetime. Approval maps workspace,
install, socket, **case root**, optional paired source/toolchain to 3..8,
retains the other socket end and services it in the existing poll loop.
Preserve the actual ticket, lease and peer checks. Other lanes supply no
approval resources. Keep collision-safe closed-default mapping, null stdin,
9 projection, 10 requests, 11 replies, no inherited launch or 12. No
protocol handles to workers.

Use shared link helpers for the following checkout duties on every private
attempt. No per-lane log format.

1. Exclusively create output/companion.log (stdout) and
   output/companion.stderr.log (stderr), distinct 0600 single-link regular
   files opened no-follow, write-only append, CLOEXEC. Pin before passing
   as Parent_Fds.stdout/stderr. Link borrows them for mapping to 1/2.
2. After full preflight, bind and open once. Peer accepts before init.
   For each index require request, actual observation, matching reply,
   independent comparison and reads, then checkpoint before next send.
   Record the first mismatch or unavailable cut including row, field,
   occurrence and remote error before losing borrowed bytes. Abort on
   failure. After N checkpoints require Close, request EOF, cleanup,
   Closed(N,0,0), reply EOF and exact normal zero wait. Preserve actual
   exit versus drain ordering. Require group finality and worker evidence.
3. Finish or abort, release caller resources, sync, recheck both named
   log pins against creation descriptors, close and hash complete files
   within the original close bound. Write exclusive 0600 companion.json
   (≤65536 bytes, unique keys, strict JSON) from actual client_evidence
   and caller observations. Include launchSha (lowercase hex), pid, rawStatus,
   exitStatus (normal code, negative signal, null if unknown), closedFrame,
   readerEOF, reaped, forced, uncertain, logsComplete (JSON booleans),
   firstError (null on success), cleanupCount and ordered cleanupErrors,
   stdout and stderr File.record values.
   Preserve overflow as failure and retain diagnostics. Never infer a
   wait from zero-initialized status. Missing observations remain explicit.
4. Stage independently inspects and rechecks all three files even on
   failure, retaining companionLog, companionStderrLog, companionProcess
   and companionExitStatus in process.json. Match report to launch,
   both files and wait semantics. Require complete clean evidence, no
   forced or uncertain outcome. For approval apply native_tests.exact
   once to [main.deskproof_session], actual exit and complete decoded
   stdout + newline + stderr. Preserve both originals. Reject missing,
   duplicate, substituted or failing states on either stream.
5. Stage supervises checkout through both diagnostic EOFs and exact wait,
   retaining both paths, pins, hashes, status, forced flag, first failure
   and all cleanup errors. Bound forced drain and wait too. Never lose
   child ownership on descriptor restoration failure. Runner and companion
   have separate groups. Killing the runner proves nothing about its peer.
   Signal only proven owned processes before reap, never after uncertainty.
   Missing reports, leaked writers, failed cleanup, late or partial evidence
   block success. Preserve available logs independently if another is bad.
   Surface receipt write failure to the coordinator. No retry or fallback.

## Freeze evidence required

Keep all 13 Python controls (replace obsolete golden bytes), three Odin
parent tests and all 29 Control variants including parent descriptor and
service refusals. Keep peer-only selection. Add independent literal golden
vectors for both records, absent and present worker, public absence,
nonzero waits and full modes. Check every matrix cell and invalid boundary.

Require a foreground Darwin integration in test_stage.py using separate
test-only transport/control/{checkout,peer}/main_darwin.odin sources.
Compile the checkout against checkout link and independently build the
peer from its unchanged staged source against the pinned staged import
layout. For approval stage control/peer/entry_darwin_test.odin with the
peer main as a package main test build selected
exactly as in the transport table. Pin separate actual builds and receipts
in an isolated control inventory. Keep these controls outside lane recipes
and acceptance. Drive real run_history, descriptor mapping, bind/open,
accept/next/reply/closed, exchange/checkpoint/finish and evidence collection
on the **same Python-written files**. No Odin re-encoding, copied runner
as peer, dummy decoder or mocked supervision for this gate. Compare launch
and projection hashes observed by their readers with retained files.
Exercise private init and dispatch with distinct stream markers, approval
singleton, handoff sibling and budget, and bound public no-spawn. Assert
event order at both ends including comparison before advancement.

Mutate one boundary at a time through that path. Cover old layouts,
lengths, truncation/trailing bytes, changed identity or pin, wrong projection,
mode, offset, root child or budget, missing worker and forbidden route.
Assert first rejection and zero unauthorized effects. Separately inject
post-spawn bad replies, failed comparison, late EOF, nonzero exit, timeout,
aliased/replaced/missing logs, extra test state and incomplete report.
Require visible failure, no next request after mismatch, exact cleanup and
retained evidence. Keep both original negative suites independently.

Coordinator records exact inputs, terminal statuses and complete log paths
at the repaired revision, including scoped vet, safety, check modes,
sanitizers and importer checks. Lane controls, predecessor gates, formal
and proof evidence, current integrated replay and final full suite remain
separate. This design records no execution verdict.
