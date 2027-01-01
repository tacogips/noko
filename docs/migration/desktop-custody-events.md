# Comparing private return events at the original cut

**Open.** This repairs the observation boundary of
[offline custody replay](desktop-image-custody-replay.md) at
`e198a4fe7535ff417afd7e324b4adae73dd6a74d`. All its pins, bounds,
input checks, isolation, controls, mutations and acceptance requirements
remain in force. The fixture measures local calls to delivery_pipe and
delivery_return. It has no power to decide a lifecycle transition.

## First divergence and regression

The supplied `.riela/incoming/qcor138.log` records Python 3.13.18 returning
from 1,000 sampled files and then failing the integration test on
`nominal_run.itf.json row 5: event identity`. No aggregate passed.
`.riela/incoming/qevent138.log` follows 13 original directed inputs through
close, using synthetic local resources. Its driver compares only the first
eventful cut of each file and omits many empty cuts and teardown events.
It is diagnostic evidence only. Neither transcript supplies a shell exit
record here. Do not import the driver or take pins from these logs.

Keep the failing prefix in a reader-owned regression under
`tests/native_completion/services/regressions/custody/nominal-probe.itf.json`
when implementing. Extract states 0..5 inclusive from the authenticated
part00 original (seed 12345, 62 states, SHA-256
`38e74741830601d3eb9fb140850664c982cf44fa67f3d8500b83e06ba7e6a81a`).
Retain the header, all Full cells and indices. Give the six-row test its
own byte pin and test-only Entry for decode, never inventory membership.
This is the shortest original prefix through the failure. In a fresh
session snapshot init, then advance once each for armed select, entry60,
entry61, freezeL and the following literal stimulus. Require five empty
unsupported snapshots followed by this partial and checked cleanup.
Also isolate the final pair as a two-event comparator unit regression.

```python
Stimulus("setupProbe",2,"L","none","none","none","none","setupProbe","none","none","slot60")
Partial(((("E","none","setup"),("free","none","none")),), "absent", "Local return-pipe effects only.")
Event(1,"parent",288,2,"endpoint.prepare.enter","control",None,None,None,None,None)
Event(2,"parent",288,2,"endpoint.setupProbe","control",60,1,None,"OSError:9",None)
```

288 illustrates session 1. Both results are absent. The comparator excludes
control, expects the actor as owner and expects a lone probe with symbolic
EBADF. Changing only its handle whitelist still fails. Require the original
diagnostic before repair, then partial with exactly E/none/setup checked.
Keep the original integration test independent of this reduction.

## Interfaces and smallest changes

All files below live in `tests/native_completion/services`. Keep the frozen
slotted records, field order and literal domains of the
[Python boundary](desktop-image-custody-replay.md#python-boundary) exactly.
Entry and Expected belong to custody_itf, Comparison to custody_compare,
the following values through Snapshot to custody_types. Here S means str,
I means int, Opt means int | None and Edge means Literal[0,1,2].

```text
Tag = Cell = tuple[S,S,S]
Store = tuple[tuple[Tag,Cell], ...]
Violations = frozenset[tuple[S,S]]
Result = Literal["skipped","ok","absent","refused","unavailable"]
Stimulus(op:S, edge:Edge, actor:S, handle:S, source:S, cause:S, shape:S,
         site:S, selection:S, progress:S, target:S)
Observation(state:Store,last:Stimulus,result:Result,violations:Violations,dispatchError:bool)
Event(serial:I,owner:S,generation:I,edge:Edge,operation:S,handle:S,fd:Opt,
      requested:Opt,returned:Opt,error:S|None,digest:bytes|None)
Partial(cells:Store,result:Result|None,reason:S)
Snapshot(value:Observation|Partial,events:tuple[Event,...])
Entry(corpus:Literal["sampled","directed","control"],ordinal:I,part:S,name:S,
      size:I,sha256:bytes,rows:I,source:S)
Expected(index:I,state:Store,last:Stimulus,result:Result,violations:Violations,dispatchError:bool)
Comparison(status:Literal["complete","partial","unsupported","mismatch"],
           checked:tuple[Tag,...],differences:tuple[S,...])
start() -> Session
advance(session:Session, stimulus:Stimulus) -> None
snapshot(session:Session) -> Snapshot
observe(session:Session) -> Observation
close(session:Session) -> None
decode(raw:bytes, entry:Entry) -> tuple[Expected,...]
inventory(root:Path,evidence:Path) -> tuple[Entry,...]
bound_inventory(root:Path,evidence:Path) -> ContextManager[tuple[Entry,...]]
read_trace(root:Path,entry:Entry) -> tuple[Expected,...]
compare(expected:Expected,actual:Snapshot) -> Comparison
replay(root:Path,entry:Entry) -> tuple[Comparison,...]
consume(entry:Entry,row:Expected,actual:Snapshot,comparison:Comparison) -> None
publish(totals:dict[str,object]) -> None
replay_corpus(root:Path,evidence:Path,consume:Callable[[Entry,Expected,Snapshot,Comparison],None],
              *,publish:Callable[[dict[str,object]],None]|None=None) -> tuple[int,int,int]
```

1. Reader owner changes custody_compare.py, test_custody_compare.py and
   the regression only, with a private sibling custody_events.py and
   test_custody_events.py if needed. Replace the invented patterns, support
   and measurement code together. First cover setup through adoption,
   then the return and challenges, then integrate accounting. A private
   `measure(last: Stimulus, events: tuple[Event,...], prefix: Prefix) -> tuple[Store, Result | None, Prefix]`
   consumes an already selected local cut or raises InvalidEvidence.
   Prefix is comparison scratch for one trace, holding the serial, session
   token and two independent histories below. Commit the new prefix only
   after exact comparison. No Expected, result, fixture helper or model
   input to measurement. Keep custody_itf.py, custody_inventory.py and
   their tests intact, including exact twin names. Only the reader opens
   evidence. inventory alone closes its scope. Use read_trace inside one
   live bound_inventory, through final recheck and checked closes.
2. Endpoint owner alone owns custody_session.py, custody_fixture.py and
   test_custody_session.py. Keep custody_types.py unchanged. No change to
   passing cut names, order, cells or successful calls is needed to fix
   row 5. Independently expose the missing read-only audit described below
   and harden the worker boundary. Keep isolation, checked barriers, real
   calls and lazy codec import. Never import the reader or its tests here.
3. Reader owner joins the audit once available. No direct access to private
   Session fields in replay. Keep audit integration open until present.
   No production, model, gate, scheduling, validation tool or package
   change. The coordinator owns all execution and independent review.

## Prefix invariant

Every checked tag has exactly one current claim and its prescribed evidence
from this invocation. Prior samples bind identity and byte continuity only.
They never supply a missing current claim. Keep a fresh noncopyable Session
per ordinary trace, init snapshot before any advance, then only the current
validated last once per index. Repeated snapshot reads return the same
immutable batch. observe raises IncompleteObservation on Partial. Admit no
file names, expected states, outcomes, future inputs or control flags into
the fixture. No re-execution from a checkpoint.

Use wire_label and all eleven coordinates. Below P and K mean model parent
and child. E is 2/L/X/60/5869/768 and D is 1/X/Y/61/4808/726 in order
edge/P/K/slot/cap/one length. Unless specified site equals op and every
unused string is literal `none`, including selection. A slash below separates
arguments, never alternative matches. Follow custody_session._request,
_parked and _outer_is_parked independently in the reader.

* With no worker only P setupProbe targeting slot60 or slot61 on its own
  lane starts one. Cause none, occupied60 or occupied61 matching that slot,
  or probeError. Only the free path continues. Other inputs before a worker
  leave it unstarted. This allows a fresh isolated probe after outer work.
* Require in sequence P allocate, configure, lift/T, dropW/W, spawn/T
  source A, dropT/T, K adopt/C source A, send/C source A with one or
  maximum, dropC/C, exit source A target zero, P wait source A target
  zero, read/R source A with same shape and complete, eof/R target
  positiveRead, decode/R same shape **with source none**, dropR/R.
  A maximum first read can instead be partial followed by one complete
  read of the same shape at site read. Track the actual pause and extent.
  A second partial, continuation fault or unrelated read cannot stand in
  for completion. In particular eof at site read, a one-frame partial,
  foreign-valid, malformed and other-kind are outside this slice.
  The worker's duplicate barrier has no public command.
* Two terminal challenges replace the next operation. While awaiting exit
  accept P read/R A at site exit with cause none. While awaiting the first
  read accept P read/R B at site read with cause wrongObject. Both use the
  sent shape and complete. The private command cause live belongs only to
  the former. Both refusals spend registration. No subsequent local claim.
* While awaiting send only K execCheck/C and K parentCheck/C source A
  park the lane. While awaiting read only P group source A target
  zero/assured parks it. These labels themselves have no measurements.
  Edge zero parks active workers only for freezeX X A, measure Y A,
  finishY Y A, manifest X A, after X A, removeX X without source and
  log L A (last letter denotes source where present). Every other edge-zero
  input blocks **all started** lanes. A nonparked unsupported lane input
  blocks that started lane permanently, leaving its sibling alone.
  Thus D join after dropR cannot block E. Neither join nor unwind discard
  (pendingValue or lostCustody) is transparent on its own lane. Keep the
  raw prefix for cleanup, discard eligibility for further claims, never
  erase effects or infer a cleared pending cell. No general exception for
  idle, faults, delayed transfer, waitGap, publish, release or unwind.
* Mirror the actual command defaults. Private request is [op,cause,shape,
  progress] with unused entries `none`. Translate occupiedNN to occupied,
  pass send shape, read shape and progress, and challenge cause as above.
  In particular decode validates the stimulus shape but sends three
  defaults after op. The paused decoder already holds the frame. Never
  inject a raw Worker fault via a similar public label. The session's
  next_op alone cannot distinguish first read from continuation. Guard
  this in the comparator and reject inconsistent worker replies. The
  endpoint owner should distinguish a paused continuation using measured
  progress so it cannot forward wrongObject or another partial to the
  already running read loop. That loop currently consumes only command
  progress on resume. Do not suppress any effects already emitted. An
  impossible extra effect or contradictory supported prefix fails closed.

Init reason is `Initialization is unobserved.` Unsupported inputs use
`No local endpoint observation for this input.` and later blocked lane
inputs use `Local custody is open after an unsupported effect.` Require
Partial((), None, reason) with empty events. Local batches use the reason
in the regression. Require exact reasons in joined replay. A supported
attempt missing evidence is a mismatch even if it reports unsupported.
Never choose support from actual emptiness. A gap always prevents full
correspondence. No authority follows from parking an independent worker.

## Raw event grammar

The following notation expands to the literal Event fields. Each line
is one ordered batch, except where explicitly continued. Match every event
once with no suffix, optional padding, sorting, name conversion or field
wildcards. In `operation/H(f,q,r,e,d)` H is handle and arguments mean fd,
requested, returned, error, digest. A dash and every omitted trailing
argument mean Python None, including an omitted argument list. H defaults
to control. Owner defaults to literal parent. Child blocks and explicit
child events use literal child. Owner is the emitter, independent of actor.
Use exact built-ins throughout, reject bool as int, unknown handles, blank
atoms, malformed tuples and invalid Unicode. Revalidate even constructed
values. Preserve operation-specific error strings and raw 32-byte SHA-256.
Never equate a missing number with zero.

Serial starts at 1 and increments by one across both workers and cleanup.
Empty cuts consume nothing. Generation equals
`(session_id << 8) | (edge << 4) | token[handle]` with positive session_id
from start, constant across lanes, and tokens control 0, R 1, W 2, T 3,
C 4, A 5, B 6, sentinel 7, stray 8. Require the whole token including
unused bits. Equal generation across different emitters is possible for A.
T and C have different generations even at the same slot. Reject replayed
sessions and cross-lane splices including substitution of the first batch.
Bind the high bits independently via the session audit before publication.
The counter is local to one interpreter. Never compare IDs across processes
as global identities.

Bind R,W to distinct acquired nonnegative pipe fds outside reserved slots
and stdio, T and C to slot s in separate processes. Track live numbers per
worker and owner until the one close attempt. Bind A and B to their actual
Popen references in the fixture, positive PID a or b on spawn and the
corresponding handle token thereafter. Verify every PID occurrence. A
numeric PID alone cannot prove distinct objects or defeat PID reuse.
Never compare fd numbers across workers as identities.

Use G=F_GETFD, F=F_GETFL, S=F_SETFD, c=FD_CLOEXEC, n=O_NONBLOCK,
w=O_WRONLY and read access O_RDONLY. On the recorded Darwin host G,F,S
are 1,3,2 and c,n,w are 1,4,1. Require exact sampled flags for that
platform and phase. Initial R/W are 0/1, configured R/W are 4/5, T and
inherited/adopted C are 5. The recorded C pre-close after write is
**65541** (5 plus 0x10000). Preserve that raw word. Allow only documented
platform/phase variations with the access and nonblocking checks intact,
never mask arbitrary bits. F_GETFD is c except inherited C before adoption
where it is zero. Require actual FIFO mode from fstat (4528 measured),
not a boolean. For this Darwin profile enforce the recorded values above,
including file mode. Dynamic samples require valid platform domains and agreement
on reuse. Do not pin run-specific PIDs, identities or timestamps.

```text
Sample(H,f,l,b,i) =
  sample.identity/H(f,-,-,-,i) sample.F_GETFL/H(f,-,l) sample.F_GETFD/H(f,-,b)
Close(H) =
  Sample(H) endpoint.close.attempt/H(f) endpoint.close/H(f,-,0)
  sample.afterClose/H(f,-,-,EBADF)
Budget = endpoint.deadlineNs(-,t)
Check = endpoint.cancelled(-,-,0)
```

Sample(H) abbreviates the bound fd, phase flags and identity digest of
ASCII repr((st_dev,st_ino,st_mode,access mode)) from that handle. Bind
on acquisition, require stability and W=T=C digest continuity through
inheritance. Require separate R identity with read access. Digest equality
alone cannot establish custody. Budget records the actual finite caller
deadline in monotonic ns, positive for normal calls. Check is a callback
sample only. Validate deadlines within captured invocation time bounds
where available. Neither event measures an internal clock comparison.
Keep the real one-second production limit even across pauses.

The cell list after each batch is exhaustive. Unqualified fields have tag
(lane,none,field), handle fields (lane,H,field), atoms padded with two
literal none values. Require sorted unique Store equality, then compare
every cell to the current expected store, including unchanged values.
Live(H) means life owned, number original, nonblocking and cloexec from
Sample as yes or none. Closed(H) means released, free, none, none in
that order plus attempted yes and closePhase settled. Pre-close sampling
is evidence and its fields are overwritten in the same reply. Require
result ok unless specified. An interior ok attests only reaching its
barrier. Count an entire call only at its checked exit.

### Prepare, transfer and adoption

```text
free       endpoint.prepare.enter endpoint.setupProbe(s,G,-,OSError:9)
occupied   fixture.collision/sentinel(s,-,-,-,i) endpoint.prepare.enter
           endpoint.setupProbe(s,G,c) endpoint.prepare.exit(-,-,-,RuntimeError)
           fixture.sentinelIntact/sentinel(s,-,-,-,i)
probeError endpoint.prepare.enter fixture.probeError(s,G,-,EIO)
           endpoint.setupProbe(s,G,-,OSError:5) endpoint.prepare.exit(-,-,-,OSError:5)
allocate   endpoint.allocate/R(r,-,r) Sample(R) endpoint.allocate/W(u,-,u) Sample(W)
configure  for H=R then W at f:
             endpoint.configure.setBlocking/H(f,0,0) endpoint.configure.getBlocking/H(f,-,0)
             endpoint.configure.fcntl/H(f,G,c)
           Sample(R) Sample(W)
lift       endpoint.lift/W(u,s,s) Sample(T)
dropW      Close(W) Sample(R) Sample(T) endpoint.prepare.exit(-,-,0) endpoint.passFd/T(s,-,1)
spawn      Sample(T) fixture.spawn.passFd/T(s,1) fixture.spawn/A(-,-,a) child Sample(C)
dropT      endpoint.spawned.enter/A endpoint.spawned.binding/A(-,-,a) endpoint.transferDebt/T(s,-,1)
           Close(T) endpoint.spawned.exit/A(-,-,0) endpoint.transferDebt/T(s,-,0)
adopt      [all child] endpoint.adopt.enter/C(s) endpoint.adopt.fcntl/C(s,G,0)
           endpoint.adopt.fstat/C(s,-,mode) endpoint.adopt.fcntl/C(s,F,w|n)
           endpoint.adopt.fcntl/C(s,S,0) endpoint.adopt.setFlags/C(s,c)
           endpoint.adopt.fcntl/C(s,G,c) Sample(C) endpoint.adopt.exit/C(s,-,0)
```

* Probe supplies only setup free/occupied/error and result absent/refused/
  refused respectively. Require matching errno class and number (EBADF
  and EIO), no allocation on refusal and intact owned sentinel byte and
  digest only for collision. The injected EIO branch has no sentinel.
* Allocate and configure each supply Live(R), Live(W). Lift supplies
  Live(T) even though W is the duplicate source. Preserve the checked
  F_DUPFD_CLOEXEC call and target. DropW supplies Closed(W), Live(R),
  Live(T). Require the singleton pass set before the real closed-fds spawn.
* Spawn supplies Live(T), Live(C), spawnCount 1, spawnPass sole and
  result **None**. No transferDebt cell or caller verdict there. DropT
  supplies Closed(T) and transferDebt **none**. Check both debt samples
  around the actual close and binding before it. The transient 1 is no
  post-cut cell. Adopt supplies Live(C), adopted yes and writerOrigin A
  from checked inheritance. Leave adoptParent, exec protection and real
  ancestry open.

### Send, completion and receive

Let V be the uniquely matched independent vector, m its length, h its
SHA-256 and H(x) SHA-256 of exactly x. Keep the four bounded candidates
private. Build them independently on the reader side using the hand-packing
precedent in test_delivery_return.py, without importing the fixture,
production codec or tests. Its golden pins differ from this fixture.
Use big-endian NKPR, byte version 1, byte edge and u16 body length.
Paths are u16-length-prefixed bytes. One uses /w, /t/ followed by byte ff,
/c, /s. Maximum uses slash and four slash-separated runs of the respective
letter w,t,c,s of lengths 255,255,255,254. Body in order:

* workspace path, 16-byte integers 100,101,102, tool path, 32 ASCII M,
  command then script images. Each image packs its path, ten signed
  16-byte integers (19, inode, 0o100700, effective uid, 20, 1, 23, -1,
  217, 0), then 32 ASCII c or d respectively. Inodes are 305 and 306.
* Two u32 parent words (900 for one, 2147483647 for maximum), four
  32-byte runs of byte values 17 through 20, u32 151 or 16777216
  respectively, then three 32-byte runs of ASCII i, a, b.
* Only E appends 16-byte integers 101,102, tool path and one parent u32.
  Bind uid to the isolated execution account. Logged whole hashes are
  examples for that account. Never learn the vector from an event.
  Check each digest against bytes, including both split pieces separately.

```text
send       [all child] endpoint.send.enter/C(s) Budget Check
           endpoint.send.decode.enter/C(-,m,-,-,h) endpoint.send.decode.exit/C(-,-,0) Check
           endpoint.write.enter/C(s,m,-,-,h) endpoint.write.exit/C(s,-,m,-,h) Check
dropC      [all child] Close(C) Check endpoint.send.exit/C(s,-,0)
exit       fixture.exit.arm/A(-,-,a) child fixture.child.exitAck/A(-,-,0)
           fixture.child.controlEOF/A fixture.exit.observed/A(-,-,a)
           fixture.exit.waitid/A(-,CLD_EXITED,0)
wait       fixture.wait.enter/A(-,remaining_ns) fixture.wait.exit/A(-,-,0)
first      endpoint.receive.enter/A(r,-,a) Budget Check Chunk Check Check
continued  Chunk Check Check
eof        endpoint.read.enter/R(r,q) endpoint.read.exit/R(r,q,0,-,H(empty))
           Check Check endpoint.frameGate/R(r,-,m,-,h)
decode     endpoint.receive.decode.enter/R(r,m) endpoint.receive.decode.exit/R(r,-,0) Check
dropR      Close(R) Check endpoint.receive.exit/A(r,-,m,-,h)
```

* Send supplies sendCount 1, fullWrite yes, stream one or maximum,
  streamSource A. Bind decode input, one write of the same bytes and
  actual returned count and hash. No prefix event exists. DropC supplies
  Closed(C). Require the post-close callback and actual send exit.
* Exit shows the measured Darwin sequence. Only exitAck is child-owned.
  Require pre-release kqueue arm and matching NOTE_EXIT observation where
  available. pidfd fallback records a real fd on arm, otherwise identical
  ordering. With neither facility only ack and controlEOF occur, with
  empty cells and result None. These events still require validation and
  separate reporting. They cannot satisfy kernel completion. With observed
  exit require childState exited and ok. Only a real non-consuming waitid
  sample supplies kernelStatus at exit. For the measured zero case require
  code CLD_EXITED (1), status 0. Without waitid support or with a verified
  empty WNOHANG sample that cell stays open. Never silently accept loss of
  an available sample. Require the entire measured sequence for the pinned
  Darwin examples. The existing ledger cannot distinguish an empty sample
  from an omitted event on a capable host. Leave that variant unverified
  until directly instrumented. No later wait can fill
  the gap. Wait requires positive remaining budget at most 45 billion ns,
  one actual Popen.wait on A, returncode agreement and zero. It supplies
  reapCount 1, waited A, status zero, childState reaped, kernelStatus zero.
  A nonzero exit or signal is a divergence here. Never poll to manufacture
  a wait or infer drain, group status or an earlier returncode.
* Chunk expands to endpoint.read.enter/R(r,q), then only for the first
  split fixture.readLimit/R(r,17), then endpoint.read.exit/R(r,k,j,-,
  H(V[offset:offset+j])). q is cap+1-offset and k equals q except 17 for
  that limit. Require 0 < j <= k, offset+j <= m and exact chunk bytes.
  Derive offset from prior returns, starting at zero. The first split
  returns 17, the sole continuation returns the remainder. Otherwise
  require m in one read. Compare measured shape and cumulative progress
  with the label after classification. All positive reads supply
  readShape, readProgress and receiveSource A. Only first supplies
  receiveObject A, receiveCount 1 and ioObserved yes too. The second
  digest covers the suffix alone. No new receive, deadline or count.
* Require offset=m before eof, q=cap+1-m strictly positive, empty digest
  and whole gate hash. Supply eof yes, frameGate real, streamAccepted yes.
  No EAGAIN, zero request, total length or decode can substitute for EOF.
* Decode supplies decoded yes and decodedSource A. Neither receive.decode
  event has a digest. Parent.receive's wrapper checks EOF and equality to
  accumulated data, hashes its immutable frame at frameGate, pauses inside
  that same invocation, then calls the real edge decoder on that same
  local frame. Bind the gate once to this R, registration, extent and
  still-paused call. Require the exact enter, successful return marker
  and callback before the close barrier. Reject a second gate, stale
  digest, missing exit or injected digest field. There is no independent
  observation of the decoded object's fields. Without that continuous
  binding the standalone events cannot prove source. If the wrapper ever
  loses continuity, require a new direct measurement before credit.
* DropR supplies Closed(R), readerReleased yes and pending A only after
  the checked return of identical bytes. The last event uses A and the
  former R number even though R is released. No join or publication
  beyond the provisional local return is witnessed.

### Refusals with an intact reader

All events here are parent-owned. Wrong object requires waited A and
prefixes this batch with fixture.spawn/B(-,-,b), fixture.wait.enter/B(-,
remaining_ns), fixture.wait.exit/B(-,-,0) under the same wait checks.
Require the independently distinct waited zero object B. Set U=B, p=b,
z=0. Live requires A still held at the post-dropC exit barrier without
exit, wait or poll. Omit that prefix and use U=A, p=a, z=None.

```text
endpoint.receive.registeredStatus/A(-,-,z) endpoint.receive.enter/U(r,-,p)
fixture.readTrapArmed/R(r) Budget endpoint.receive.exit/U(r,-,-,RuntimeError)
endpoint.receive.invalidated/A fixture.readTrapUntouched/R(r,-,0) Sample(R)
```

No cancellation callback, successful receive, read or close in this batch.
Require refused, Live(R), receiveCount 0, receiveObject none, ioObserved
none. The fixture checks invalidation, failed state and retained reader,
traps reads and prohibits wait/poll/communicate. Require the later intact
payload audit as well. B's wait is never A's reap. Failure of a trap
invalidates the run even if the eventual state looks right.

## Retaining the whole invocation

Today _events appends each batch to Session._ledger by edge and close
stores the cleanup suffix in _cleanup_events. _replay closes but cannot
reconcile either through the public API. Expose this narrow addition in
custody_session, independently of the current Snapshot grammar:

```python
@dataclass(frozen=True, slots=True)
class Audit:
    identity: int
    delivery: tuple[Event, ...]
    export: tuple[Event, ...]
    cleanup: tuple[Event, ...]

def audit(session: Session) -> Audit: ...
```

Only after close, including diagnostic retrieval after a failed close,
return immutable copies of the existing per-edge lists (including cleanup)
and cleanup tuple. Do not reopen the session, mutate a cut or retry close.
An audit cannot clear a fault. Retain primary and all cleanup failures in
order, including evidence conversion failures. Keep failed raw replies
for diagnosis even when no Event can be built. On success compare each
edge projection of consumed cut batches followed by cleanup to that
edge's ledger exactly, then require globally contiguous serials in original
consumption order, the actual identity and no unconsumed tail. Reject
repeated identities in a corpus. Buffer only one trace and bounded
aggregates. No sorting to repair event order. No publication on failure.

Require cleanup in started-worker order D then E. For a regular close
expect the following according to actual outstanding resources:

* A parked prepare unwinds in place, closing held W, T, R in that order,
  skipping only absent or spent handles. A parked receive closes its R
  in finally. A parked writer closes C in the child on stop, including
  before adoption or at the pre-close barrier. For each use Close(H)
  with teardown.close.attempt and teardown.close in place of the two
  endpoint operations. sample.* keeps its literal names and owner.
  No synthetic normal call exit on interrupt.
* After completed prepare, parent cleanup reaps A then B if still owed.
  For unreleased A, require the child cleanup batch then parent
  fixture.child.controlEOF/A before teardown.wait/A(-,-,0). Already
  released but unwaited A needs only that wait. No second wait for
  collected children. For refusal then require teardown.payloadRead/R
  (r,cap+1-offset,j,-,H(chunk)) in order through a positive-request
  empty read, with bytes exactly V. Only then close outstanding T and R
  in order. Audit no handles left, checked child streams and supervisor
  EOF and exit. Each worker ends with parent teardown.supervisor.wait
  on control returning 0. Even a completed or refusing probe needs this
  if a worker was started. No events for an unstarted lane.
* Preserve real errors, teardown.kill and subsequent wait, damaged
  sentinels, unknown status, surplus data or timeout as failures. Never
  credit cleanup toward modeled release, discard, wait or reader calls.
  Check the entire suffix separately, including endpoint/sample/fixture
  names emitted during unwind. Silent resource checks in the fixture
  are obligations of that owner, never exported as imaginary events.

Harden actual gaps before claiming independent reconciliation. Rig.reply
clears its mutable batch. Child relay currently merges cells into a dict
before checking duplicates, Worker drops final claims and some child
proofs are ignored. Validate exact six-element cut replies, expected
barrier/result, sorted unique triples and allowed claim domains before
merge, disjoint child claims, proper emitter and token even before relay,
and the sole inheritance proof at spawn (otherwise null). Check final
teardown claims against cleanup samples separately before discarding the
temporary representation. Validate failed replies separately and fail
closed. Enforce exact nine-field raw rows, handle/token association,
canonical 64 lowercase hex when present, and exact types before decoding.
Preserve 256 events, 197 claims and 65,536-byte private framing per cut
per worker, 45-second watchdog, existing 3-second teardown budgets and
bounded retries for short control I/O only. Ensure all failure paths
retain evidence and reap descendants, including transport failure and
forced group termination. No real home, live host, inherited secrets or
desktop. Restore local interpositions and release each handle once.

### Fault boundary

Only the two setup refusals and two challenged reads above are supported
public faults. Retain every private Worker test and its raw observations
separately. Never translate a command-only fault into an ITF observation.

* missingCloexec clears after setFlags (fixture.clearCloexec/C returning
  zero on s), reads back zero, closes C and exits adopt with RuntimeError.
  The model separates adoption and execCheck. The current child returns
  after its fault-path exit request without the ordinary exiting ack.
  Do not drive that path as a successful public exit. Keep it open and
  use checked stop as in the private test. If explicit exit is exercised
  there, repair the missing real barrier in the child first.
* Short/zero sends record fixture.writeLimit/C with actual 17/0 extent
  and limited digest between write enter and exit. Require actual count,
  exact prefix hash, checked close and RuntimeError. Cancellation samples
  1 before RuntimeError and expiry samples 0 before TimeoutError (OSError serialization
  includes errno, including `TimeoutError:None`). Neither reaches I/O.
  Malformed and otherKind alter the submitted bytes after validation
  (BAD! magic or opposite kind), with the same limit event and actual
  changed hash. Overflow appends fixture.appendByte/C with request and
  return 1 and hash of x after the full write. Preserve that extra effect.
* Retained writer uses fixture.retainedWriter/stray at dropT with its
  own fd and writer identity before T close. The actual read error is
  BlockingIOError with EAGAIN, never EOF. This differs from a later
  leak stimulus at dropC. Never anticipate it. Fault receives run without
  normal read/decode pauses. Keep actual positive chunks, zero or error,
  overflow ValueError, real decode failure ReturnRefused where reached,
  finally close and receive error. No successful pending. Private
  duplicate logs Budget then endpoint.receive.duplicate/A with RuntimeError.
* closeFault inserts fixture.reuse/sentinel with replacement fd, requested
  old fd and identity after the attempt. Require the actual EINTR error
  (InterruptedError with errno), no successful afterClose, life
  close-uncertain, number original, flags none, attempted yes, closePhase
  uncertain. Require intact reused number and teardown.sentinelIntact
  with matching digest, never retry. All private fault names, unexpected
  reads and additional fields are forbidden in ordinary success batches.

## Acceptance remains open

Use the following as indexed assertions after replay, never as dispatch
input. These are the measured examples in qevent138.log. Check all
intervening open cuts, both prefixes and every cleanup tail too.

| Original names | Required observations, init indexed zero |
| --- | --- |
| nominal_run, maximum_complete_run | E setup through adopt 5–12, D 15–22. D send/dropC/exit/wait 27–30 and read/eof/decode/dropR 32–35. E 41–44 and 46–49. Each has 234 cut events on the recorded platform. Preserve nominal terminal probe. |
| maximum_split_run | Same setup. D reads 32–33 then eof/decode/dropR 34–36. E send 42, reads 47–48 then 49–51. Require 244 cut events on that platform. D reads 17 then 4791 requested at 4792, E 17 then 5852 requested at 5853. Both EOF requests are 1. One-frame EOF requests are D 4083 and E 5102. |
| setup60_collision_run, setup60_error_run | E refusal at 5, five or four events respectively. |
| setup61_collision_run, setup61_error_run | Preserve E prefix, D refusal at 15 with the corresponding five or four events (75 or 74 total). |
| E_wrongObject_run, D_wrongObject_run, origin_twin_run | Refusal at 46, 32, 32 respectively, after A wait and distinct B wait (224, 177, 177 events). E challenge includes D success through dropR. |
| E_live_wait_challenge_run, D_live_wait_challenge_run, wait_twin_run | Refusal at 43, 29, 29 respectively before A exit (214, 167, 167 events). E challenge includes D success through dropR. |

1. Preserve every existing test. Replace only the invented synthetic
   transcripts and their associated expectations with literal independent
   real-protocol batches. Keep compare as a single-cut diagnostic with
   exact local validation, contiguous positive serials within its batch
   and no corpus credit. A standalone probe starts at 1. For dependent
   cuts use _compare with a genuinely validated prefix for positive
   provenance assertions. Never seed a history from Expected. Keep
   standalone tests for self-contained close and read evidence, checking
   all local constraints and independent vectors. Report missing prefix
   evidence explicitly where indispensable. No relaxed branch in replay.
2. Retain expected-only perturbations with actual calls fixed, stable
   fields, full-observation rejection, constructor reversal/duplicates,
   missing observed none debt, wrong order even after renumbering,
   duplicate/surplus close or exit, foreign generation, failed close,
   missing evidence, false init success, read extent, owner, edge, digest,
   subject PID, stale second read, one-label driver, compound cleanup
   errors, pre-import control refusal and import isolation. Update doubles
   for the audit only in unit tests. Assert specific first differences.
   Mutate every event position and every optional field including None,
   every claimed cell and result, serial 0/gaps, session and lane bits,
   crossed emitters, unchanged flags, stale identities, debt order, B
   wait, traps, callbacks, prefix/suffix/whole digests, positive EOF,
   decode enter/exit, omitted cleanup and ledger splices. Reject correlated
   wrong bytes even with internally matching hashes. Test cold starts,
   all parks, unsupported blocking, discard and stop at every barrier.
3. Require exact Snapshot and Partial types, exact checked tags only for
   supplied and witnessed values, and differences on mismatch or
   unsupported. Validate full Observation against all 197 cells, last,
   result, violations and dispatchError and reject even an equal copy
   without independent whole-machine evidence. Never use a missing
   result as skipped. Stop at first mismatch, retain indexed diagnostic
   and cleanup, invalidate inventory. A malformed reply, missing required
   observation or failed audit cannot become unsupported.
4. Coordinator reruns the unchanged reader, inventory, session, comparator,
   parent, transfer and codec suites, real regression and both integration
   tests without skips. Preserve all original manifests and rechecks,
   1,720 files and 143,049 states including five inventory-only controls,
   1,715 fresh ordinary sessions, 142,873 comparisons and 141,158 advances.
   Apply the same checks to sampled occurrences. Require exact ordered
   multiplicities beyond the existing set assertions. Keep requested,
   measured results, raw effects by emitter and phase, actual completed
   calls, checked tags, open fields/reasons and cleanup separate. Preserve
   existing aggregate keys and callback contract, add separate breakdowns.
   Publish only after all audits and inventory recheck. Require zero
   complete cuts and traces and accepted false. Keep cloexec, EOF and
   veto twin gaps explicit. No coverage from silent rows.
5. Retain all [independent gates](desktop-image-custody-replay.md#acceptance-and-negative-controls)
   including isolated single-change production mutations and their first
   wrong effects, all ten refutations, the 827-state proof scope, joins,
   single-batch gap, physical rehearsal, safety, package, sanitizer,
   importer, mode, default and release checks. Preserve private complete
   logs, final exits, lengths, hashes, pins, tool and consumer identities,
   seed, limits and cleanup for baseline, failure and repair. No credit
   for incomplete logs, timeout, fixture failure or skipped integration.
   Only minimized regression inputs go under tests. All generated evidence
   stays private under .raven.

This comparison of existing calls introduces no new lifecycle or exact
algorithm. Only a genuinely new state machine needs a reviewed Quint
invariant, simulation and check before implementation. Only a new exact
algorithm needs a Lean theorem and proof. Neither is proposed. Shared X,
real ancestry, joins, containment, drains, cleanup races, independent
readback and final decisions remain open, including
P1-READBACK-UNOBTAINABLE-REAL-ANCHORS. No delivery credit or new
verification result.
