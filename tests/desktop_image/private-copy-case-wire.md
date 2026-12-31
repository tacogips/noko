# Step 2, direct synthetic case 1

This clarifies the private socket in [the approved consumer](private-copy-consumer.md)
at 1aeb6cb51. It reconciles the Darwin test at
`69b369b2449cb099f7eeeaedc88e78abc84a41d6` and the Python fixture and
controls at `b254ddf19f983e418c78e07023612bcf52ccca4a`. Neither draft alone
defines the format. There is one encoding, no negotiation or legacy fallback.

**Invariant.** A match requires the frozen plan, actual calls and both sides
of every exchange to agree, with all independent observations intact through
reap and delayed reread. Acknowledging bytes cannot certify a later return.
The first discrepancy permanently excludes a match. Preserve the physical
prefix, primary and cleanup even if the channel fails.

Only the ordinary five short files, empty PATH, one 0600 sentinel
`sentinel` containing `keep`, synthetic mode-2 records, no fault, direct
route and case u32 1 qualify. Keep the parent's exact disposable inputs,
spaced paths, pre-stage build cut, immediate post-stage baseline, independent
inspection, creation pins, Darwin metadata and both outer leases. Keep each
launcher workspace lock separate and released before native work. Freeze
the case, independent byte expectations, strings, IDs, deadline rules,
sizes, part count, complete event and exchange tables, disposition and
remaining names before spawn. Freeze predicates for dynamic observations,
never values learned from the worker. Plan R from those inputs, finalize
and check R after agreement, issue G and build Open only after both kind-2
comparisons. No generation of either codec, test vector or expectation from
the other side. No new imports into the read-only oracle.

No live work, active approval traffic, host trust, network, provider,
credential, payload, tool, engine or keychain execution. Release namespace,
Produce mask 0x1f and inert signing text are syntax only. Keep real Check
refusal and genuine Release, engine stop, decoy, fault, long IO and metadata
population gates separate. No synthetic result counts toward them.

## Typed boundary and lifetime

Keep `run_synthetic_case(driver: Path, base: Path, case: Case) -> CaseEvidence`,
frozen `Case(id: int)` (exact types), and the closed parent schema.
Keep `@(test) private_copy_case :: proc(t: ^testing.T)` Darwin test-only.
Use the parent aliases n, di, dd and local. The private exchange remains
`exchange :: proc(s: ^Session, kind: Kind, body: []u8) -> (Reader, bool)`.
Reader borrows rx until the next exchange. Python uses
`Transcript(attempt, case, kinds, events)`, request(read, kind, check_body),
event(actual, prefix_check=...), reply(frame, check_body), finish(read).
Make the immutable plan and Transcript before spawn and pass them to Session.
Retain separate expected and actual objects including nested results.

Use exactly these existing n calls, with S = local.Release_Source,
X = local.Release_Source_Expected, B = n.Engine_Boundary, O = n.Engine_Outcome,
W = n.Source_Walk_Owner and Gt = n.Engine_Grant.

```odin
current :: proc(rawptr, B) -> (Gt, u64, O)
containment :: proc(rawptr, B) -> O
source_walk_open :: proc(^W, posix.FD, posix.FD, posix.FD, ^n.Approval_Projection,
                         ^local.Release_Baseline, ^n.Engine_Input, rawptr,
                         proc(rawptr, B) -> (Gt, u64, O), proc(rawptr, B) -> O) -> O
source_walk_read_source :: proc(rawptr, B, ^X) -> (^S, O)
source_walk_copy_source :: proc(rawptr, B, ^S) -> O
source_walk_stage_copy :: proc(rawptr, B) -> (n.Engine_Stage_Copy, O)
source_walk_contain :: proc(^W) -> O
source_walk_close :: proc(^W) -> O
```

Open with &owner, 3,6,4, &projection, &originalDecodedBaseline, &input,
session pointer and the two callbacks. The three forward calls receive
&owner, both reads the same &expected, copy the exact second returned
pointer. No access to private fields. One synchronous worker, no added
thread, recursive lock, dispatch or callback lifetime extension. Pin the
session, owners, independent inspect and projected storage, paths, bundle,
expected, input, allocator and callback data through contain and close.
Copy borrowed wire bytes before reuse. Borrow source and walk bytes only
while owned, never free or mutate them in the adapter. Close workspace
before store, including partial opens. Destroy native holdings via the owner,
release the inspected version and each buffer once with its original
allocator. Check allocation, arithmetic, casts and fallible teardown before
publishing success. Keep test runner memory checks independent.

## Frames

All offsets are zero-based bytes, ranges half-open, integers unsigned big
endian except signed baseline fields as already specified. No padding.
U, W, N, L are 1, 2, 4, 8 bytes respectively. A blob is N byte length
then that many bytes. Check remaining span before advancing. Require exact
exhaustion at every level. Text uses canonical UTF-8 without NUL.
Frame offsets 0 magic ASCII NOKOCPT1, 8 N payload length 5..1048576,
12 N sequence, 16 U kind, 17 attempt[16], 33 N case, 37 body.
Only request 1 ends at 17 (payload 5). Its response establishes the
nonzero attempt and case. Every other frame including empty ACK has
payload 25 + body size and total 37 + body size. Echo sequence and kind,
check binding in both directions. Child requests, Python replies once,
one outstanding pair, sequence from 1 without reset or wrap. Charge before
exchange, at most 65536 pairs, 18627 data (7), 46909 control, 93818
Transcript events. No ancillary data, trailing bytes or unsolicited frames.

Below all lengths exclude framing and binding. ACK is zero bytes. ID is
L device then L inode, pin is generation[16] then digest[32]. E below
occupies b bytes including its count. O on wire is three U in order
status, primary, cleanup. G is 255 raw bytes. Concatenation is in listed
order.

| Kind | Request | Reply |
| --- | --- | --- |
| 1 | empty | five (ID, blob path), build pin, bundle pin, tree[32], baseline[7482] |
| 2 first | observed native baseline[7482] | ACK |
| 2 second | inspected description[645] | ACK |
| 3 | N offset (4) | N total, N same offset, part (8 + span) |
| 4 | E, U step, channel[16], child[16], G (b + 288) | U step, channel[16], child[16], G, O (291) |
| 5 | E, U step, G, L native before (b + 264) | U step, G, L owner now, O (267) |
| 6 | source[799], source[799], empty, walk[569] on successive occurrences | ACK |
| 7 | U view, U member, L offset, raw bytes (10 + span) | ACK |
| 8 | E, U step, G (b + 256) | U step, G, O (259) |
| 9 | E, report[68] | ACK |

For 1 take workspace, run metadata owner, source, toolchain, release parent.
Root i starts at the sum of preceding (20 + path byte length), path starts
20 later, length at +16, path at most 1023 with all stricter component,
tool, suffix and inventory bounds. If that sum over five is x, pins start
at x and x+48, tree x+96, original x+128, end x+7610. Keep the parent's
exact 7482 layout, signed times, seal, root and independent pin checks.
First 2 uses the observed encoding only after both encodes equal the
original. Python compares before ACK and rechecks deeply at both 2s.

Rows start with N 8 then eight ordered (blob name, U kind, U role,
W mode, L length, digest[32]) from the actual native value. Each costs
48 + name length. Names in oracle INVENTORY after the root have lengths
8,19,14,19,23,27,18,35, hence 551 bytes including count. Description
offsets 0 build digest, 32 blob version (18 data bytes), 54 L number 93,
62 rows, 613 tree digest. Source offsets 0 U view 1 or 2, 1 build pin,
49 bundle pin, 97 raw revision[40], 137 blob darwin-arm64, 153 description,
798 U nil bitmap 0x45. Walk offsets 0 U 3, 1 observed app ID, 17 rows,
568 U same bitmap. Require true nil directories, five nonempty files,
stage indices 1,3,4,5,7 zero-based. Keep oracle decode_inspected,
decode_source_header, decode_walk_header and decode_chunk unchanged.
No E on 1,2,3,6,7.

For 3 offset is bytes already assembled, initially zero. Immutable total T,
span min(262144,T-offset), positive with no gaps, overlaps or short middle.
P = ceil(T/262144). Projected offsets 0 blob Open of length A, 4+A R
digest, 36+A Policy digest, 68+A seven consecutive blobs of lengths
7,7,97,8,97,9,64. T = A+385 <= 1048961. Open offsets 0 NOKOIMA1 and
version byte 1, 9 channel, 25 child, 41 argv digest, 73 G, 328 blob R,
332+len(R) blob Policy. A = 336+len(R)+len(Policy). Preserve caps
524288/262144/1048576 for R/Policy/Open. Thus five parts exercise the
outer codec only. Keep all independent version-1 encodings, role vectors
15/16/15, literal command and NUL hash, projection, policy and path checks.
G offsets 0 operation 1, 1 namespace 1, 2 caller, 18 run, 34 nonce,
50 attempt, 66 zero review, 82 request hash, 114 policy hash, 146 zero
manifest, 178 workspace ID, 194 metadata owner ID, 210 parent ID,
226 zero destination[20], 246 mask, 247 L grant deadline. Compare every
byte including fresh distinct IDs with the independent issuance and
re-encoded native grant. Retain both external pins separately.

At 4/5/8 step is at b, G at b+33 for 4 (channel b+1, child b+17)
or b+1 otherwise. Before at b+256 for 5. Replies use the same offsets
with b=0, now replacing before, O at 288/264/256 respectively. Echo
and check actual boundary against stored grant and planned step both
ways. At 4 check owner open return in E, deep custody, sentinel-only
parent, time and unconsumed state before one irreversible fixture spend.
Require accepted reply before forwarding. At 8 require independent removal
permission for the original consumed Private_Copy boundary and continuing
custody even on unwind. No current, new spend or forward authority from 8.

## Actual batch E

One U count 1..64 followed by exactly that many records. At relative
record offset 0 U call, 1 U phase (0 entry, 1 return), 2 U step,
3 N ordinal, 7 U status, 8 U primary, 9 U cleanup, 10 U publication.
Only returns of 32 and 34 append at 11 L native after, 19 L echoed
owner now, 27 O original owner result. Thus record i starts at
`1 + 11*i + 19*k` where k counts earlier extended records (i from zero),
`b = 1 + 11*count + 19*extendedCount`. Parse by validated tags and frozen
shape, never search for a delimiter. Entry result bytes all zero.
Ordinal starts at 1 per call code across the attempt, advances on entry
only and matches its return even across batches. Step is di.Effect
0 None (JSON null), 1 Produce_Grant, 2 Build_Argv, 7 Source_Recheck,
8 Private_Copy. Use actual enclosing step, including on cleanup.

| Code | Call and origin |
| --- | --- |
| 1 | Baseline_Decode, local.baseline_decode of original |
| 2,3,4 | Workspace_Open, Store_Open, Bind from workspace_open twice and workspace_bind_stage_metadata |
| 5,6 | Build_Inventory, Release_Inventory from inspect_build_baseline and inspect_release_baseline |
| 7,8,9,10 | Baseline_Equal, Encode_Original, Encode_Observed, Inventory_Bytes from baseline_equal, two baseline_encode calls with exact sizes and both byte comparisons |
| 11,12 | Inventory_Ack around first 2, Inspect_Staged from local.inspect_staged |
| 13,14,15 | Workspace_Close, Store_Close from workspace_close in order, Inspect_Ack around second 2 |
| 16,17,18 | Open_Decode from approval_decode, Parse and Decide from di.parse_image_command and decide_image_command |
| 19,20,21 | Project from approval_project, Expected from approval_source_expected, Bind_Projection from request decode, G encode, bindings, clocks and path guards |
| 22,23 | Walk_Open from source_walk_open, Consume around fixture 4 |
| 24,25,26 | Read from source_walk_read_source, Baseline_Matches from adapter local.baseline_matches, Continuity from distinct pointers, release_source_same_continuity, disjoint buffers and all-byte equality |
| 27,28,29,30 | Copy, Walk, Contain, Walk_Close from the four corresponding source_walk calls |
| 31 | Descriptor_Close around actual closes 3,6,4 in order |
| 32,33,34 | Current nested forward callback, Containment nested removal callback, Direct_Current explicitly invoked by after_native |
| 35,36,37,38 | Source_Observe around baseline comparison and stream, Disk_Observe around empty 6, Files_Stable revalidating both held views, Walk_Observe around independent walk validation and stream |

Codes 5,6,12 carry dd.Decision 1..7 Allow, Malformed, Mismatch, Stale,
Busy, Unauthorized, Recovery_Required and dd.Publication 1..3 Unchanged,
Committed, Recovery_Required. Require Allow/None/None/Unchanged. Never
cast a decision to engine status. All other publications zero. O status
1..4 Complete, Refused, Failed, Unknown. Errors 0..19 None, Invalid,
Bounds, Allocation, Version, Metadata, Icon, Image, Record, Pin, Membership,
Identity, Stale, Busy, Authority, Recovery_Required, Unsupported, IO,
Cancelled, Timeout. Reject invalid/unknown encodings and inconsistent
tuples. Only 1,0,0 matches clean O. Record actual engine and callback
returns verbatim before adapter checks. For error-only and predicate
wrappers retain the driver's success triple or Refused/error/None
encoding, explicitly labeled adapter results. Preserve raw errors, bool,
decision (including Read_Authority), sizes and close diagnostics locally,
including failures that prevent transmission. No invented native outcomes.

## Frozen merge and exact lengths

Freeze the following kind word with the parent full-progress assumptions.

```text
1 2 2 3^P 4
(5^6 5 6 7^5) (5^6 5 6 7^5)
5^152 5 6
5^39 5 6 7^5
8^33 9
```

The isolated 5 after each power is direct. Accumulate actual events in
execution order since the preceding E, including the entry making the
present request. Start at handshake with no events. Transfer the pending
batch exactly once, retaining it on failure. Its enclosing call returns
only after reply. No lookahead, flush on other kinds or fabricated pair
at receipt. In the table + is entry, - return, [i] both consecutively,
ranges concatenate pairs in ascending order. Lengths are unbound request
bytes, including E. All 32/34 returns include the extension.

| Request | Batch in order | count | b | length |
| --- | --- | ---: | ---: | ---: |
| 4 | [1] through [22], +23 | 45 | 496 | 784 |
| first 5 of read 1 | -23 +24 +32 | 3 | 34 | 298 |
| first 5 of read 2 | -34 +35 [25] -35 +24 +32 | 7 | 97 | 361 |
| first 5 of copy | -34 [26] +35 [25] -35 +27 +32 | 9 | 119 | 383 |
| first 5 of walk | -34 [36] +28 +32 | 5 | 75 | 339 |
| other nested 5 within any one call (199) | -32 +32 | 2 | 42 | 306 |
| each direct 5 | -32 -F +34, F respectively 24,24,27,28 | 3 | 53 | 317 |
| first 8 | -34 [37] [38] +29 +33 | 7 | 97 | 353 |
| remaining 32 eights | -33 +33 | 2 | 23 | 279 |
| 9 | -33 -29 [30] [31] [31] [31] | 10 | 111 | 179 |

Step 0 through [22], 1 on 23, 2 on first read through first -35,
7 on second read through second -35 including [26], then 8 through
the last close. Match each delayed return to its own entry step, never
to the next request's step. For example first 5 of copy carries the
second direct return at 7. The raw owner open and four forward outcomes
are precisely -22 and the four -F records, replacing the Python draft's
standalone triples. Check them immediately there and again in 9. Keep
all seven actual pairs including contain and close once each.

For each exchange feed its decoded E first to Transcript.event in wire
order, then the Python exchange entry on actual receipt and its return
after checked full reply write. This is evidence arrival order. It does
not move a native entry to the point of its return. Keep Python exchange
names in kind order inspect_inputs, inventory_compare/inspect_staged_compare,
projected_inputs, consume, current/direct_current, read_observation/
disk_observation/walk_observation, member_bytes, containment_permission,
final_result. Use sequence as their ordinal, null step for 1,2,3,9,
otherwise the planned active step. Return result is the actual owner
decision on 4,5,8 and terminal fixture validation on 9, otherwise null.
Use distinct worker names as in the code table with per-code ordinals,
null entry result, actual typed return names, checking publication and
extension separately via prefix_check. Preserve every original exchange
pair and seven native pairs. Replace Python's guessed native events
with the true nested pairs. Never insert missing events from the plan.
Keep partial observations on malformed input or failed send.

There are 203 nested and four direct currents, 33 containment permissions,
40 other calls (35 codes plus extra Read, Baseline_Matches, Source_Observe
and two extra Descriptor_Close). Thus 242 E batches, 280 worker calls,
560 records including 207 extensions. Control 249+P, data 15, pairs
264+P, individual frames 528+2P. Merged events 1088+2P including the
exchange pairs. For P=1 and 5 respectively require 265/269 pairs,
530/538 frames, 1090/1098 events. No extra events for internal checks,
socket EOF or runner teardown. Record these separately.

### Derivation from the clean native path

Count each actual callback once. These are expected sites for this
revision, not evidence that an indistinguishable private branch ran.

* In [source_read](../../odin/desktopimage/native/source_read_darwin.odin)
  each public read gives entry live, lease at release_read_locked entry,
  lease before release_revalidate, lease inside it (see
  [delivery](../../odin/desktopdelivery/local/release_source_darwin.odin)),
  post-read live and final live. Keep native baseline comparison before
  stage/continuity checks and final live. The fixture's [25] compares
  again after direct current. It cannot see the locked temporary.
* [Copy](../../odin/desktopimage/native/source_copy_darwin.odin) starts
  with two source_read_copy_gate lives, five source_valid hash samples
  and one parent current. Visit Candidate, Source, App, Contents, Plist,
  MacOS, CLI, Main, Storage, Resources, Icon in that order. For each,
  capture with outer check, metadata entry, after sibling scan, after
  creation metadata read, outer check. For each file immediately add
  write before/after, chmod before/after and sync before/after. Then
  reverse directories Resources, MacOS, Contents, App, Source, Candidate,
  chmod pair for the first four, sync pair for each, then parent sync
  pair. Finally visit all eleven forward, on each file first observe
  (check, compare current, check), on every slot reopen with two checks.
  Total 8+55+30+8+12+2+15+22 = 152.
* [Walk](../../odin/desktopimage/native/source_walk_darwin.odin) opens
  eleven forward, rechecks once, then per file rechecks around observation
  and samples before comparing. Recheck after measurement, repeat both
  second-pointer gate lives and all six locked samples in source_read_final,
  recheck, close temporary descriptors in reverse, copy check and final
  current before edges. Total 11+1+15+1+2+6+1+2 = 39. No third public
  Read, extra effect or stream for that private comparison.
* [Contain](../../odin/desktopimage/native/source_cleanup_darwin.odin)
  visits all eleven in reverse, one check before unlink and two around
  parent sync each. Explicit close follows. No added permission on close.

Each file fits one 128 KiB write, one 1 MiB comparison block per pass and
one 256 KiB transport chunk at offset zero. Keep all tighter role and
record bounds and original 256 KiB plist, 16 MiB icon and 512 MiB per
image maxima for the general contract. No truncation. Unplanned attempts,
short native progress or additional samples fail this row, preserving
actual work. Transport fragmentation does not add pairs.

### Current delivery

At +32 or +34 save Sample.event as the zero-based index of that worker
entry in actual.prefix. Bind the request sequence, step, ordinal, G and
native before to that sample. Verify actual callback boundary before
send. Python checks consumed grant, both leases, named and held roots,
originals, sentinel, cancellation and custody on every request. Keep
its own clock_ns owner now and second local sample before sending,
oracle.check_current and independent history. Retain that second sample
in private diagnostics. It cannot stand for native after. Record owner
result at decision and write success separately. Native samples after
receipt, validates exact reply and returns the checked tuple only on
success. Record what actually leaves the callback, including a local veto.
Require positive nondecreasing raw monotonic ns throughout, previous
high water <= before <= owner now <= Python second sample <= native after
< grant deadline <= request deadline, also check both expiries separately.
Advance local high waters on every reading, including after, never reset
on step change. Preserve the previous accepted now check too.

The next E starts with that return, possibly after a full observation.
Join it before granting the next permission. Compare owner echo and O to
the saved decision, validate native after with check_current against the
saved prior history, check delivered O separately. Only unchanged validated
G and owner now may leave on success. Source deliveredGrant and deliveredNow
from the actual native return operands, checked equal in the worker to
the request G and echoed time before using this compact representation.
Use SHA-256 of canonical G in Sample and decimal u64 times. On refusal
keep the actual empty grant/zero time distinction from missing delivery.
Never fill delivered fields on send alone. A missing return stays incomplete.
The last direct 5 returns in first 8, last 8 returns in 9. Adapter checks
on the worker are immediate even when reporting is delayed.

At 6 validate before ACK. Empty 6 waits for deep recheck and observe_copy.
For each stream compare actual bytes before each 7 ACK. Hold the fifth
through iterator exhaustion, compare_source or compare_copy against both
disks and first observation, independent reopen, measured member evidence
and deep custody. Reject surplus by next kind. Keep both source snapshots
immutable, walk buffers disjoint from both, and all independent metadata,
loader, listing, identity, seal and exact byte checks through delayed reread.

## Terminal evidence and handoff

At b in kind 9 place the following fixed report. Offsets relative to b
preserve the Python 48 bytes and the worker's additional 20 bytes.

| Offset | Type and source |
| --- | --- |
| 0,3,6,9,12,15,18 | O each from saved Walk_Open, Read 1, Read 2, Copy, Walk, Contain, Walk_Close returns |
| 21,25 | N actual consumed count, N actual later/trap count |
| 29,30,31 | U last completed forward step, U flags, U badMemory (0/1) |
| 32,36,40 | N handlesBefore, N handlesAfter, L leakedBytes |
| 48 | O fixture completion including explicit cleanup and descriptor checks |
| 51,55,59,63 | N control including pending 9, N data, N actual parts, N containment samples |
| 67 | U consumed latch (0/1) |

Cross-check all seven raw results with E, both counts against the peer's
own counters and the complete plan, pre-9 control 248+P, consumed count
and latch both one, traps zero, last 8, flags exactly 0x1f, badMemory
and leakedBytes zero. All eight O must be clean. Trace outcome is the
walk return, containment and close independent. Derive last from completed
direct work, traps and laterEvidenceEmpty from the actual direct call
inventory and absence of later outputs. No engine row, engine trap
coverage, signing stop, receipt or successful Produce can be asserted.

Set bits separately from retained observations, never from a constant
or overall success. Bit 0 requires distinct read pointers, nonoverlapping
files, unchanged descriptions, nil slots, lengths, hashes and byte equality
through walk. Bit 1 requires successful release_source_same_continuity.
Bit 2 requires fresh disjoint walk files. Bit 3 requires no later work or
evidence on this direct path. Bit 4 requires complete worker FD censuses.
Measure exact set 0..6 after inherited protection before native work and
again after owner close before closing mapped directories (report 7,7).
Then check all three close results and exact set 0,1,2,5 before reporting.
Do not compare 7 to 4 as equal or replace enumeration by arithmetic.

For allocator evidence require actual scoped tracking around the operation,
including inspected version and native allocations, checked frees, live
bytes and bad operations. Free owned operation and heap transport buffers
before measuring, using fixed bounded stack storage for final request and
empty reply (rebind rx safely, no stale aliases or deferred second frees).
Keep tracker bookkeeping separate and check its teardown. Require independent
fatal bad-memory runner result through test exit. Neither draft's plain
context allocator, planned CLEAN nor a zero exit supplies a numeric leak
measurement. If tracking, full FD census, isolation, closure or an exact
observation is unavailable leave the case unmatched, with null unavailable
evidence. No sentinel value on wire for success by omission.

Python must also have completed compare_copy, check_contained with only
the original sentinel, all actual prefix checks to this cut and deep
custody before sending the final bound empty response. Transcript.reply
validates pending sequence and body before the write. Record exchange
return only after full write. Write failure permanently aborts even if
Transcript advanced. Python then shuts down write, calls finish for exact
event exhaustion and EOF, drains both logs and waits for the direct child.
Worker consumes the exact ACK, shuts down write, requires peer EOF without
data or rights, closes 5 once and checks the result in the test. No tenth
kind, second ACK or wait before replying. The worker cannot attest its
future close, runner teardown, parent logs or wait in 9. Require observed
EOF both ways, checked endpoint closes, exactly one selected passing test,
final zero wait and complete logs separately. EOF alone cannot prove ACK
consumption. Keep both leases and original handles through immediate and
delayed (at least 0.1 s) post-child deep comparisons, including on failure.
Only after teardown compare complete actual with immutable expected and
all CaseEvidence requirements.

Keep the parent's one foreground direct child, no intermediary exec,
absolute pinned driver, isolated private HOME/XDG/temp, C locale, denied
network and no loader inheritance. Reject even empty NOKO_PACKAGING_DRY_RUN
before sanitizing. Duplicate all sources CLOEXEC above destinations
(minimum 20), map null/logs to 0..2, workspace/parent/connected local
stream/store to 3..6, no extras. Close temporary copies and child endpoint
immediately in Python. Protect and verify the worker map immediately,
including IDs, paths, modes and peer type. Never unlock shared descriptions.
Keep nonblocking duplex poll with concurrent bounded log drains, SIGPIPE
suppression, exact short transfers, EINTR/EAGAIN handling, reject truncation
and ancillary rights and dispose received FDs. Preserve absolute 5 s worker
exchange and EOF windows, 120 s request horizon, grant one second earlier,
launcher deadline at grant, tighter applicable limits and 2 s emergency
drain. No deadline renewal. Preserve finite attempt limits and cancellation,
cap waits by remaining time and tighter 20 ms poll bound. No new threads.
Keep 16 MiB per log, drain overflow and fail incomplete. Record absolute
stdout/stderr paths, checked writes, sync, close and final exit or signal.
Never log raw wire or payloads.

On any refusal stop forward work, preserve pending events and actual errors
in bounded redacted diagnostics, retain first primary and first cleanup
independently. Keep source_read_locked precedence (latched callback with
delivery cleanup, nonclean delivery, post-read veto, baseline Identity),
nil/empty output, fencing, Failed IO/Allocation and Unknown uncertainty
or recovery. Do not normalize away close-only failure. Attempt explicit
containment under independently valid custody only, then close even after
failure. A poisoned socket cannot grant removal. Fence uncertain remnants,
never blindly delete or retry. Stop and reap the owned child, finish drains
and preserve partial evidence even when no valid 9 is possible. No rescue
by later success, resumption or fallback.

## Independent acceptance still required

* Darwin must add the step on 4 both ways, check the full binding, retain
  actual returns, implement measured flags, counters, resource scope and
  terminal suffix, and keep actual batch emission. Python must request-check
  offsets on 3, decode E and echoes on 4/5/8/9, replace inferred calls,
  retain both clock cuts and deferred delivery, validate the entire report
  and preserve transport, oracle and wait checks. Neither writes the other's
  plan. No changes to production, oracle, check.py or offline readers.
* Before joint execution require independently hand-authored offline byte
  controls on each side for both directions, all table lengths and batch
  splits, including the mixed-step batches. Check exact ACK 37, initial
  request 17, first 2 request 7519, second 682, 3 request 41, full part
  reply 262189, 4 request/reply 821/328, 5 replies 304, 8 replies 296,
  9 request 216. Source, disk and walk requests total 836, 37 and 606
  bytes respectively. A 7 request totals 47 plus actual file length.
  For a codec-only maximum T use four full parts then
  385 bytes (last frame 430). Also exercise T=262144 and 262145, last
  replies 262189 and 46. Reject 0, 1048962, parts 0/6, and invalid
  inner sizes independently. Preserve the existing projection, inventory,
  signed-stat, time, binding, dry-run and plan tests. Require separate
  literals and counts, no capture/replay of the peer as golden data.
* Mutate every field, enum, length ±1, offset, placement, step, ordinal,
  owner/current echo, raw vs reported outcome, primary and cleanup,
  publication, flags individually, counts, resource readings and binding.
  Drop, duplicate, reorder or move a return across a batch. Test missing
  last extension, rollback, zero and deadline equalities, cancellation,
  evidence drift, malformed grants, unexpected rights, short IO, loss at
  last reply, trailing data, close failure, leaks, overflow and abnormal
  wait. Require exact first rejection, no extra permission and actual
  cleanup. Retain all parent boundary, fault, owner-only and mutant gates.
* The coordinator owns isolated execution, implementation review and
  evidence by exact revision with final exits and complete log paths.
  Preserve type/vet, package/importer, modes, safety, fatal memory,
  sanitizer, allocator failure, reader, dry, preflight, compiler identity,
  A/B, child custody and final integration gates. Keep missing evidence
  open. No checks or execution are claimed here.

The counts cover only the reviewed synchronous calls at this revision.
Keep [bounded reads](../../docs/migration/desktop-image-bounded-reads.md)
and [binding](../../docs/migration/desktop-image-evidence-binding.md)
obligations intact, including all mandatory lease sites, pre/post and
physical cuts, 64 KiB read caps where required, 1 MiB/256-row units,
4096 units, 100 ms, 16 MiB and 16-interruption polls, finite non-refilling
attempt budgets and strict deadlines. Passive checks cannot grant active
authority. This test does not implement or prove active polling, Q, host
barriers, authenticated exclusion, durability or full-range capacity.
If a required extra current changes the word, stop and re-review the
schedule before use. Never suppress it or learn a larger plan at runtime.

Preserve pre-state equivalence, 62 effects, 107 directed and 1,000 seeded
traces, exhaustive safety, six refutations and separate current Odin replay,
plus existing independent composition obligations. This clarification
serializes existing observations and compares fixed values. It adds no
state machine or exact algorithm. Only genuinely new arbitration, recovery
or other state machines require additional reviewed invariants, Quint
simulation, exhaustive checks, negative witnesses and implementation
replay. A genuinely new exact algorithm requires a reviewed Lean theorem
and completed proof before coding. No model or gate changes here.
