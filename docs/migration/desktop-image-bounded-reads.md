# Bounded work during native desktop image IO

**Invariant.** Every forward observation belongs to the currently admitted
operation, effect, subject and revision. While doing it, bound the work
between fresh owner checks even with no byte progress. No failed check can
yield usable bytes, a start right, a revision, a successful completion or a
receipt. Keep the actual effects and cleanup obligations of the prefix.

This designs the last bullet at [creation evidence](desktop-image-creation-evidence.md#L350-L353)
lines 350–353 only. Keep [approval](desktop-image-approval.md), its
[protocol](desktop-image-approval-protocol.md), [copy](desktop-image-copy.md),
[metadata](desktop-image-metadata.md), [tools](desktop-image-tool-execution.md)
and [held sets](desktop-image-held-set.md) in force. Some consumers below
are planned. No production session, host barrier, protected evidence delivery,
launcher integration or verification verdict follows from this document.

Only passive instrumentation of existing local helpers is proposed for
independent re-review before Q. A test adapter can veto a scan and observe
unwind. It cannot authenticate, grant, rebind, restart or perform IO.
Leave production paths unchanged. Include the pure loader, delivery reads,
native file, tree, metadata and source validation loops and scripted cuts
in existing copy and cleanup helpers. All actual currents, starts,
transport, tools, engine integration, future consumers and launcher below
are blocked requirements. No approval of one part extends to them.

## Admission and resumption (blocked)

Keep the public engine, launcher, observer, source, custody and wire contracts.
Use the existing address-stable operation owner and synchronous call stack.
The production binding knows the actual engine call site, current occurrence,
purpose, subject, policy, scope and retained issuance independently of callback
arguments. Match the entire Engine_Boundary including G and ordered step.
Refuse missing, zero, foreign, stale, recursive or out-of-scope bindings before
IO. Only the owner can bind a checkpoint. No selectable clock, backend,
ambient context lookup, thread, outstanding background read or public grant
constructor.

* Preserve each existing pre, immediate start, observation, post, source
  lease, custody and before-use check. Each required current is fresh even
  when time is unchanged. A child uses opcode 6 on its own confirmed,
  consumed channel. Require exact framing, sequence, echoes, positive
  status, complete unchanged G, registration, argv, peer, principal,
  epoch, policy, R, live lease, held and named roots, retained evidence,
  cancellation, revocation, network scope and live Handoff decision.
  Revalidate locally on delivery. Historical grants identify evidence.
  Only the active grant authorizes work. No consuming again, unlocking,
  waiting out a conflicting lock, reopening a session or extending a deadline.
* A checkpoint during work is a **poll**. Suspend at the exact instruction,
  retain flight, offset, partial write, actual physical state and observations.
  Resume there only after valid delivery. Poll never arms a start. If it
  replaces an unspent pre or renewed spawn permission, go back to that
  precise pre or renewal request before use. After a delivered post obtain
  the post again before advance. An intervening internal action returns
  without transferable permission. Recheck affected bindings and custody
  as required after acknowledgements. Never replay the action, repeat a
  dispatch, erase a spend or recursively restart a long scan on each poll.
  Drift stops work. Do the long preparation before the last immediate
  authorization wherever the existing order permits.
* Preserve the protocol's existing action boundaries. For each distinct
  internal read, write, reopen, preflight or other forward action require
  its own applicable pre, atomic live test and spend at actual start,
  physical outcome where applicable, observation and post. Internal words
  are sequential, never recursive. Loop iterations continuing the same
  admitted read or digest can poll within it. A new subject, independent
  reread or mutation cannot borrow that read. In particular split streaming
  source reads and destination writes at their real starts. Finish the read
  and check its result before authorizing the write. Check every actual
  syscall against the live host barrier including retries and short-write
  continuations. Where a retry or chunk is a separate start require the
  full fresh word. Never group separate starts to save calls. No permission
  from a local time sample, byte count, owner ack, previous post or poll.
  Require independent host evidence ordering revocation against start.
  If unavailable deny binding. An unresolved race after possible start
  is uncertain.
* No nested Call during send, service, delivery or a pending owner write.
  The current implementation itself must use bounded local cancellation,
  clock and transport checks, independent direct root checks and retained
  facts. It cannot recursively hash its operands, acquire work_lock, call
  the engine, issue a second current or ask the launcher to read for it.
  Enforce the existing absolute exchange budget even on EINTR, partial
  frames, EAGAIN and zero progress. If a required owner check cannot be
  made in the permitted lane, stop. Never defer it past use.
* Before burn use the existing host bootstrap and delivery admission only,
  including independent inspect_staged before issue. No opcode 6 in
  validation, consumption, review, terminal exchange or teardown. Launcher
  work after the child uses the independent launcher current cuts on the
  same Handoff evidence and clock history, no child sequence or reopened FD 5.

### Separate decisions at each occurrence

Keep the four engine signatures. No multi-step procedure takes a bound
Read_Checks. Begin unbound. Keep actual parse, environment decision,
confirmed registration, Open, independent stage and pin projection, input
and prefix checks. A bootstrap veto can only stop. Each row requires its
own live operation-specific decision with exact actor, argv, G, R, roots,
policy, scope, evidence and deadlines, checked again at each service,
delivery and use. No shared pre-burn allow bit. Keep pre-issue, Bind, childAsk/answer,
Open, command admission, each numbered validation and burn distinct.
Key each by operation, registration, occurrence and exact purpose,
including independently retained prior issuances. Re-evaluate at the
actual cut. Discard the decision there. Neither an earlier operation's
answer nor a different step under the same G satisfies the next check.
Before issue use the applicable proposal facts only. Never fabricate
G, a consumed boundary or a future review to run bootstrap checks.

| Context | Order before any step scratch |
| --- | --- |
| Produce | Independent pre-issue inspection and Produce authorization including build, bundle and network. No validation Call. Enter 1, consume with 5, require confirmed delivery then Grant post. |
| Verify | Independent verifier and retained Produced. Validate Produced with 2 under Verify, enter 40, consume with 5 then post. |
| Handoff | Independently confirmed review at 47 and live destination decision. Under Handoff separately validate Produced (2), Verified (3), Approval (4), in order. Local prefix including 47 cannot decide again. Enter 48, consume with 5 then post. |
| Launcher | After confirmed clean retention validate Moved against original Handoff and live decision before the loop. No child burn or Call. |

No pre-current or forward context at 1/40/48. Lost burn reply stays spent
if committed. Grant post is solely engine_complete's fresh check. For
2–39, 41–46 and 49–59 engine_enter fixes the step. Only after its
engine_current succeeds may the owner open one synchronous borrow for
that occurrence. For 60, 61 and 62 do likewise separately after each
engine_launcher_current. Match subaction at every additional current.
Include engine-side validation after callbacks. Invalidate before step
change, on stop and on every exit. Never retag a borrow. Preserve post
and commit order including reserve before final current. Keep entry
boundary failures distinct from invoked failures and launcher stop
distinct from unconfirmed move. Require a reviewed composition hook,
without casting arbitrary effects.data or letting engines mint checks.

## Typed seam and lifetime

Private Darwin imagenative sketch. Before Q use only test scripts with
synthetic boundaries. Future production adapters would be fixed on the
owner. The failure pointer aliases one operation latch initialized to
engine_ok with a separate stop bit.

```odin
Read_Checks :: struct {
    data: rawptr,
    boundary: Engine_Boundary,
    local: proc(rawptr, Engine_Boundary) -> (u64, Engine_Outcome),
    poll: proc(rawptr, Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome),
    sampled, units: u64,
    stopped: bool,
    failure: ^Engine_Outcome,
}
read_tick :: proc(c: ^Read_Checks, units: u64) -> Engine_Outcome
read_poll :: proc(c: ^Read_Checks) -> Engine_Outcome
read_veto :: proc(data: rawptr, units: u64, force: bool) -> dd.Error
read_digest :: proc(c: ^Read_Checks, bytes: []u8) -> (dd.Digest, Engine_Outcome)
read_equal :: proc(c: ^Read_Checks, a, b: []u8) -> (bool, Engine_Outcome)
read_file :: proc(c: ^Read_Checks, parent, fd: posix.FD, r: Held_File_Request,
                  a: mem.Allocator, detail: ^Held_File_Failure) ->
                  (Held_File_Observation, Held_File_Error)
read_ticket_file :: proc(c: ^Read_Checks, parent, fd: posix.FD, r: Held_File_Request,
                         name: string, a: mem.Allocator, detail: ^Held_File_Failure) ->
                         (Held_File_Observation, Held_File_Error)
```

The owner initializes one scratch record from a successful current for
this boundary. Share by pointer through nested calls, never reset on
helper entry, retry, short progress, directory or file change. No copy
of the owner. Zero state cannot admit work. Keep the clock high-water
mark, absolute deadlines, remaining calls, purpose and first failure in
the existing session across scratch lifetimes. Never decrease the engine,
source or launcher clock. Use the same authenticated current implementation
as Engine_Effects.current or Engine_Launcher.current with the private
poll purpose selected at the call site. Preserve engine_current and
engine_launcher_current comparisons. During execute keep engine start
comparison against the pre-execution clock and separately enforce all
interior samples in the owner. A later finished timestamp cannot erase
a regression. Keep source_read_live's full comparison and fencing and
source_copy_current's exact purpose. The local adapter observes only
live local facts and RAW time. It cannot answer a required current.

Use one owner high-water mark H in the authenticated RAW epoch.
Require H <= before <= owner_now <= after, retain **after** as H,
and record **owner_now** as sampled for the 100 ms threshold. Local
samples advance H only. Check age on delivery too. An already old
reply requires another fresh check before work, charging every attempt.
Compare engine, source and launcher returns to their prior clocks and
owner bracket before publishing. Keep their existing now assignments,
then merge H by max at synchronous return before the next demand,
including nested source returns. Seed each from retained history,
including launcher after child closure by independent confirmation.
During execute freeze the engine entry floor for start validation,
validate timestamps against H in order when taken, then merge after
checking returned chronology. Never treat historical start as a new
sample or overwrite H with earlier finish. Missing linkage blocks use.

Factor each local helper once with required borrowed c on checked paths.
Thread it through Held_Tree_Walk and Held_Observer to the file callback.
Keep ticket and ordinary front doors. Select unchanged bodies by static
policy only, never by missing data. Require future production replay
through the actual public engine transitions.

Across packages keep all authority and injection policy private. A private
Odin declaration cannot be called from an importer. Retain old signatures
and add only the following narrow, synchronous **veto-only** forwarding
entries where crossing a package boundary requires visibility. No new
fields on existing literals, no new dependency. In deliverylocal use
Read_Progress as a separate progress argument. Its data is
the borrowed check record and tick is read_veto, distinct from the
original lease. In packaging use a bool adapter because it cannot import dd.

```odin
Read_Progress :: struct {
    data: rawptr,
    tick: proc(rawptr, u64, bool) -> dd.Error,
}
read_release_source_checked :: proc(w: ^Workspace, e: Release_Source_Expected,
    lease: Release_Source_Lease, a: mem.Allocator, progress: Read_Progress) ->
    (Release_Source, dd.Outcome)
release_valid_image_checked :: proc(bytes: []u8, progress: Read_Progress) ->
    (bool, dd.Error)
inspect_staged_checked :: proc(w: ^Workspace, pin: dd.Bundle_Pin, a: mem.Allocator,
    progress: Read_Progress) -> (dd.Bundle, dd.Outcome)

// packaging
Inspection_State :: enum { Invalid_Argument, Vetoed, Completed }
inspect_image_checked :: proc(bytes: []u8, t: Target, data: rawptr,
    proceed: proc(rawptr, u64, bool) -> bool) -> (Os_Version, Error, Inspection_State)
```

Reject nil data or function before scanning with zero version,
Image_Format and Invalid_Argument (delivery maps to Invalid). Completed
includes ordinary format refusal. On false return zero version,
Image_Format and Vetoed. Dispatch by state first and propagate the saved
veto. Fence a missing cause as Invalid. Never infer veto from format.
The bootstrap inspect adapter uses the launcher's
pre-issue host checks under its own finite budget. The delivery lease
still calls source_read_live at its original sites. In particular the
second lease call remains after observation and before revalidation
(release_fixture_drift). The progress callback cannot supply that call.
Use file-private adapters and shared private implementations in the owning
packages. No arbitrary production caller supplies a substitute validator,
IO function or permission. Keep packaging portable and deliverylocal
independent of imagenative.

## Work and time bounds

Proposed upper limits below apply to extra checks. Any tighter existing
check wins. Before each attempted syscall, iteration of an unbounded
listing or retry, and bounded memory block, read_tick checks the binding,
stop and local time and charges one unit. Check again with zero units on
return before further forward work. Physical observation and teardown below override both ticks. Count **attempts**, including skipped
entries, dot entries, failed opens, fdopendir, interrupted stat, read,
write, sync and flock, and the EOF probe. Save errno before a callback,
clear it immediately before readdir. Account for each nested attempt
once. A memory unit is at most 1 MiB of linear work, or 256 small fixed
rows, comparisons, commands or path components, whichever comes first.
Split long names inside commands as well. In shared loops read_veto
delegates to read_tick with units 1 before and 0 after. Use force true
at the byte or interruption limit to require read_poll even if the
unit and time limits have not fired. A single tick satisfying multiple
extra limits polls once. Forward both arguments through the bool adapter.
Keep smaller existing blocks. No per-byte callback.

* Poll before exceeding 4096 units or at the first sample at least
  100 ms since the last authenticated check, whichever comes first.
  Also poll inside each continuing large byte pass after at most 16 MiB
  (count processed bytes by remaining distance to the next block boundary,
  splitting as necessary). Include a checkpoint before continuing after
  any run of 16 EINTRs, even at constant time. Count retries inside the
  lowest retrying helper. Keep stricter existing retry caps and immediate
  errors. Do not introduce retries. Extra local checks never reset these
  limits. Every successful authenticated same-occurrence forward current,
  including source_copy_current(.Forward), source_read_live (also all
  lease sites), pre, post and poll resets units to zero and sampled to
  its owner_now after validation. Never reset on containment or failure.
  Preserve byte and EINTR cuts even across other refreshes.
  Carry byte and interruption distances as checked local loop counters.
  Explicitly check on exit before publishing or reusing results. Existing
  pre/post checks can satisfy a due sample only at their exact original
  site and purpose. No coalescing mandatory checks.
* Check cancellation, positive nondecreasing CLOCK_MONOTONIC_RAW ns,
  epoch, strict G and R expiry, then live authority and operand custody.
  Require local-before <= owner <= local-after and continuity with the
  retained samples, including equal samples. Recheck after a reply and
  after blocking calls. Use the earliest applicable absolute deadline
  including original tool start_after plus pinned timeout, request,
  grant and transport limits. Check order before subtraction, capacity
  before addition and ranges before casts. Cap waits by remaining time
  and the existing 20 ms child poll limit. No restarting relative time.
  Repeated interruption of a pending exchange cannot initiate a poll.
  Bound that exchange locally by its deadline and a finite host attempt
  budget even on a stalled clock. Require the same independent finite
  limits for launcher and containment loops. Refuse missing limits.
  In particular require a positive finite attempt allowance per pending
  exchange and per non-child observation, charged before every attempt
  including retries, never refilled by a successful poll. At zero stop
  before the next attempt. Exhausted time is Timeout, cancellation is
  Cancelled, invalid clock or missing authority is Authority. Preserve
  the session's refusal for sequence exhaustion and uncertainty on loss.
  For a consumed child with no progress, a run of interrupted preads
  costs at least one exchange per 16 attempts. Even with frozen time
  it cannot continue past 16 times the remaining calls plus 16 attempts.
  An endless stream of unrelated entries similarly costs at least one
  exchange per 4096 attempts. This argument requires the inner transport
  and owner service themselves to terminate or fence independently.
* Charge every actual child Call, including validations, burn, repeated
  currents, reacquisitions, 7, 8 and terminal, exactly once against
  65536. No wrap, borrowing, reservation of success or new sequence.
  Exhaustion stops even if terminal cannot be sent.
* These are cooperative bounds. No synchronous design bounds elapsed
  time inside one kernel call, allocator, framework decode, signature
  evaluation or descheduled interval. Bracket such calls, reject late
  success, retain independent owner deadline enforcement and containment.
  Never promise a wall-clock response without host evidence. Preserve
  mandatory exact reap even when forward time has expired.

### Capacity calculation, conditional on the complete trace

There is **no** full-range success budget under these constraints. Size
validity and ability to finish a journey are separate. Keep the exact
input bounds. The following is a feasible arithmetic envelope for planning
fixtures, neither a new acceptance limit nor evidence a native run fits.
Charge actual Calls once at send even on loss. Open, service and Reply
cost time and attempts but no second sequence number. Use checked running
totals, never multiply untrusted sizes to decide permission.

* Base P/V/H costs are 83/16/28. Count 0/1/3 validations, one burn,
  one Grant post, two each for 38/6/11 remaining steps, four submission
  Calls (two each of 7 and 8) in P and one Terminal each. All additional
  currents, including submission renewals, cost extra.
* For the five source files sum ceilings separately at 128 KiB (W)
  and 1 MiB (M). Three 64 MiB executables, 16 MiB icon and 256 KiB
  plist give W=1666 and M=209. At three 512 MiB maxima W=12418 and
  M=1553. Charge 2W for the existing before/after checks and budget
  another 2W for distinct write pre/post, without reusing either
  custody current. Keep the live barrier right at pwrite. Charge 2M
  for validation and comparison. Other clean source_copy currents are
  1 initial + 11 captures × (2 checks + 3 custody) + 9 chmod × 2 +
  12 sync × 2 + 5 observations × 2 + 11 reopens × 2 = 130.
  Three locked reads × (2 outer + 3 lease + 1 final) and two copy
  gates × 2 add 22. Thus P starts at a provision of 7317 or 53013
  Calls before remaining work. If any validation needs another distinct
  word charge it too. Never assume thousands of independent actions
  inside a custody scan are free. The trace must justify which syscall
  iterations merely continue an admitted observation.
* For H at 49 budget four Calls per positive full or final block
  (read pre/post and write pre/post). For 256 MiB DMG, one checksum
  block and up to four 256 KiB-manifest blocks this is 4 × 4101 =
  16404. Charge EOF probes, creation, metadata, sync, independent
  readbacks and later cask separately. Every extra read or suffix write
  start costs another two at least. No short progress in this example.

| Clean target, Calls per child | Produce | Verify | Handoff |
| --- | ---: | ---: | ---: |
| Above including base | 7317 | 16 | 16432 |
| Byte polls, total processed 128/64/64 GiB | 8192 | 4096 | 4096 |
| Unit polls, 2^24 / 2^23 / 2^23 units | 4096 | 2048 | 2048 |
| Time polls over 600/300/300 s | 6000 | 3000 | 3000 |
| Drain, 1600/600/600 iterations at ten Calls | 16000 | 6000 | 6000 |
| Other internal words, 5000/3500/3500 at two | 10000 | 7000 | 7000 |
| Additional individual required currents | 2000 | 1000 | 1000 |
| Reacquisitions and other excess Calls | 2000 | 2000 | 2000 |
| Total | 55605 | 25160 | 41576 |

Use these simultaneous workload assumptions, never category quotas.

1. Sum each actual byte pass separately, including pread, write, hash,
   equality, clone, loader scans, sort moves and every repeated tool
   measurement. A continuing pass of n bytes needs at most floor(n /
   16 MiB) distance polls. Charge any forced partial-end check separately.
   For example 15 walks × 6 passes × 208.25 MiB consume 18742.5 MiB
   of P before source, tools, ZIP, DMG or further passes.
   For a concrete distribution allow 32 GiB source and unsigned copy,
   32 GiB app walks, 48 GiB tool and archive passes and 16 GiB other
   work in P. At 208.25 MiB the first allocation holds 157 full passes.
   In each V/H allow 16 GiB walks, 32 GiB tool passes and 16 GiB
   sets and transfer (64 DMG passes at target before sidecars).
   Include both operands where a comparison touches both. Count both
   inspections per set at 39, 41/46, 49 twice, 54, 55, 56 and 59
   (2/4/12 DMG passes respectively), plus two at launcher 61. Preserve
   every other pass. Track units independently including directory,
   metadata, sibling growth, sorting, component, ticket and retry loops.
   Even 512 units per write-side custody check at target consume
   3332 × 512 = 1705984 units. For instance budget 96 GiB
   P or 48 GiB V/H as 16 KiB iterations each with a syscall and
   a memory unit, and the remaining 32/16 GiB as 64 KiB iterations
   with the same charges. This uses 13631488/6815744 units, leaving
   3145728/1572864 for custody, smaller fragments, all extra processing
   and non-byte loops. P retains 1439744 after those custody checks.
   Charge extra hash or compare blocks separately when not already
   included. Never price a whole scan as one unit. Mandatory refresh splits unit intervals,
   so extra unit polls cannot exceed floor(total units / 4096).
   Time-only polls consume disjoint 100 ms intervals between owner
   samples on this clean trace (responses within 1 ms). Charge delayed
   deliveries already due again separately. No EINTR here. For faults
   add each forced interruption poll, retry word and displaced token
   explicitly. Never bound iteration count by elapsed time alone.
2. Charge drain stop checks every iteration. Ten allows four separate
   stdout, stderr, child observation and poll words plus two checks.
   Count ready, EOF, short, EAGAIN and immediate wakeups too. For example
   20/6/6 seconds of full 20 ms waits cost 1000/300/300 iterations,
   leaving 600/300/300 for other turns. Streams at cap can require
   64 full reads each per tool plus probes, more on short reads.
   No inference from stream cap to a maximum count of empty waits.
   Other words cover source and stage reads, metadata, listings, opens,
   reopens, probes, walks, creation, mode, sync, records, trust,
   preparation, measurements, launches, signatures, mount and publication.
   For example allocate P 1500 for source and copy, 3000 for tools and
   walks, 500 for records and closure. V/H allow 2500 for tools and
   walks and 1000 for remaining set and publication work each. Count
   extra engine_current, lease, renewal, use and final samples individually.
   Each displaced pre, renewedSpawn or post costs another Call even if
   displaced repeatedly. Require per-site counts before relying on any
   allowance. If the actual decomposition exceeds an estimate, recompute
   the total, never collapse words or skip a check.
3. One sufficient timing profile charges 1 ms per complete exchange
   including protected service, 1 GiB/s aggregate linear processing,
   10 microseconds average additional cost per unit including local
   samples and syscall overhead, 100/45/45 s for tool and wait stalls
   and 100/60/60 s for remaining costs including setup, evidence,
   scheduling, sync and closure. Rounded up, P takes at most
   56+128+168+100+100=552 s, V 26+64+84+45+60=279 s and H
   42+64+84+45+60=295 s. These are required performance assumptions,
   not measured guarantees. Require each exchange strictly inside its
   own remaining budget and each tool including checks inside its
   original pinned deadline independently. Averages cannot excuse a
   single late cut.
4. Outside child sequences allow for example 60 s bootstrap, 60 s
   between operations including independent review, and 60 s launcher
   finish. For each such window 8 GiB, 2^20 units, 10000 direct checks
   at 1 ms including all polls and 25 s other work fit (8+11+10+25=54).
   Include the six launcher brackets, wait, fresh observations,
   reservation, cleanup and release. Require actual policy slack at
   each cut, e.g. more than 600/300/360 s remaining on respective G
   at child entry including H finish and more than 1380 s across
   the illustrated schedule on R if all windows fall within it.
   Never request extensions. Keep terminal half-close, exact EOF,
   independent reap and group absence within their own constraints.
   A sample finite host profile needs room for every pending exchange
   separately (e.g. 4096 attempts for both directions and service),
   and every non-child window (e.g. 2^21 local attempts including
   retries plus independently charged exchanges). Require actual limits
   from the host. Exhaustion fences, never waives mandatory teardown.

The acceptance ledger must enumerate each occurrence by operation, step,
subject, purpose and loop, with actual starts, attempts, bytes, units,
clock brackets, displaced tokens, sequence before and after and stop
reason. Reconcile totals against the independent wire log and remaining
time at each prefix including pending service and final closure. Require
successful checked target traces and exhausted large and stalled traces.
No complete trace exists for the missing consumers.

At the same remaining allowances H has room for 5990 further full
blocks, hence 10086 DMG blocks (630.375 MiB) **only if** all rescans
still fit their rows. At 1 GiB even the DMG alone costs 65536, at
1.5/2 GiB 98304/131072. At the streamed maximum 2^61−1 bytes it
requires 2^45 blocks. Even Verify alone cannot cover one such pass
with 16 MiB polls (2^37−1 polls). At maximum source sizes P has
only 12523 Calls left under the above costing, less than the target's
48288 remaining provision. This last comparison shows a missing
maximum-case budget, not impossibility for every P distribution.
No finite success bound covers arbitrary siblings, retries, slow service
or tool output timing. Retain the full role limits and exhaustion
behavior. Large-case completion remains an explicit unsolved dependency.
A different start or transfer contract would need separate approval and
proof. This design proposes no batching, larger block or sequence reset.

## Coverage and refusal order

Implement at the lowest shared loop reached from each site, including its
failure branches. Preserve earlier argument checks, short circuits and
comparison order. At an attempt, save the result, errno, ownership and
possible effects first. Classify an already observed failure before a
later sample. On success check locally before processing the next block,
hashing returned bytes, forwarding them or publishing. An interruption
eligible for retry has no successful progress. A veto there prevents the
retry. Never run a later forward check to overwrite an earlier error.

### File, directory and metadata

* In [held_file](../../odin/desktopimage/native/held_file_darwin.odin)
  cover stat, at, exact_entry (open dot, fdopendir, every readdir through
  EOF), edge, check_edge, metadata and both forms of observe, including
  repeated edges. Preserve invalid ticket/name/full-pin checks, sizes,
  trusted mode and uid, parent and device, flags, regular single link,
  byte spelling, aliases, named and held equality and full stamp.
  Preserve scope, moved rules, generation, birth, binding, provenance,
  ACL, ticket and expected custody before allocating or reading content.
  Compare expected length and nonzero hash before reading. Preserve
  post-hash edge, metadata equality, final edge **then** content mismatch.
* Charge inside held_file_pread including retries and the final one-byte
  probe. Keep 64 KiB positional blocks, checked u64 remaining, off_t and
  retention conversions, positive short progress exactly once into the
  existing SHA-256 context, exact final length. Early EOF or extra byte
  is Identity, impossible count or hard error IO. Keep positive role
  limits, signed size, HELD_SHA256_MAX_BYTES and retained dd.MAX_IMAGE_BYTES.
  No image-sized scratch, mmap, changed shared offsets or caller allocation
  for streamed ZIP/DMG. Never finalize or compare a partial digest.
* In held_tree_fs cover fd_stat, named, open, open_node, list, parent
  fstatvfs and all edge, parent, visit and recheck paths, including outer
  scans skipping unrelated names. Check the independent observer's open
  and close and the original walker's own held_tree_hash, then
  held_tree_match_bytes on its separate fd. Keep 16 KiB, exact probe,
  short progress, Bounds for length/count, Pin for byte disagreement,
  IO for hard error. Preserve rechecks around the callback, ID and size
  before digest, pinned content, loader check, exact executable clone in
  bounded pieces, stage comparison, inventory, seal, ticket and frozen
  mount checks. The callback bytes expire on next call or return.
* Include held_metadata_parent_route, scan, capture_create and
  capture_created before and after creation, empty-directory scans,
  sibling collection, directory counting, sorting and equality.
  Both link conventions remain. Do not cap unrelated siblings to the
  layout size. For checked sorting use the same unsigned padded-name
  comparison with an interruptible implementation of the existing sort
  (propagate failure at comparisons and block moves). A comparator
  returning false on stop while sort keeps running is insufficient.
  Bound growth copies too, using checked fixed blocks for large sibling
  storage if necessary. Preserve duplicate and stable-stat checks.
  Bracket both metadata rounds, both xattr views, ACL, size probes,
  exact reads, provenance domain and length, ticket comparisons and
  hashes. Keep atomic xattr reads intact and their smaller caps. Preserve
  immediate mkdirat-to-first-nofollow-stat adjacency. Record creation
  risk before any interruption. Never retry exclusive creation.
* For every directory reader include ignored, malformed and duplicate
  entries, unrelated outer siblings and EOF. Use independent positions,
  respect each reader's spelling, inode and membership rules and existing
  EINTR policy. Do not turn a hard readdir error into EOF. Copy borrowed
  dirent fields before reuse. Include planned held-set parent, root and
  Casks scans, every repeated pass and all final edge checks.

### Source and private copy

1. In [release_source](../../odin/desktopdelivery/local/release_source_darwin.odin)
   include workspace_descriptor, directory_current and pin_named_path
   components, work_lock and release_custody's separate contention probe,
   including both flock retry loops. Preserve independent opens, Busy
   versus failed proof of owner, checks inside the lock, and final custody.
   Check release_exact_names/list_install, node opens and revalidation,
   release_read/read_node/read_exact (cap each pread at 64 KiB), evidence
   reads and reload, release_readback/readback and release_reopen of
   both records, every app file and all build images. Keep original
   read_exact IO on zero or impossible progress, readback Identity on
   unequal bytes, and size, stat and name checks. No added EOF semantics.
2. Follow release_open_stage into open_staged too. Cover exact_names and
   list_names, read_leaf and finish_node, inspect_tree, bundle_dirs,
   verify_tree and verify_member, load_stage_metadata including
   read_install's existing interruption bound, recursive verify_stage_node
   listings and final held/named checks. Keep cleanup paths and recovery
   mappings. Preserve release_observe_app's comparison of actual staged
   executable bytes to build bytes, every independent hash_bytes,
   plist rendering, icon and tree checks, release_revalidate and final
   continuity capture. Keep all nine pins and exact raw evidence. No
   replacement of one pass by a previously computed digest.
3. Chunk source_read_matches_stage digests and source_read_compare
   equality, including both saved slots at source_read_copy_gate and
   the temporary fresh locked source_read_final. Keep Build_Argv first,
   Source_Recheck second, exact pointer and immutable first baseline.
   No nested lock, recursive source_read, new read at intervening effects
   or baseline refresh. Keep all checks in source_copy_source_valid and
   source_copy_observe including original 1 MiB current checks, held-file
   readback, full subsequent pins and Stale comparison. Keep unsigned
   walk_stage_copy independent, including its full reread and final
   comparison to original source. Pre_Ticket already requires a seal.
4. Include source_copy_check, edges, list, capture custody, reopen,
   parent deltas, post-write stat, chmod and sync, including their inner
   retry loops. Preserve all checks before each 128 KiB maximum pwrite
   and after progress, mode changes and sync. Recheck immediately before
   mutation after long validation. Zero write fails, excessive count is
   uncertain. Retain actual partial length, allow only prescribed stat
   changes and preserve Unknown after interrupted sync followed by denial.
   Keep .Containment separate through these same helpers, with its own
   bounded custody checks and no forward poll. Never let denial skip close.
5. Include engine_prepared_source, Private_Copy's independent copy.files
   digests and engine_walk's executable validation even after callbacks
   return. Preserve their Identity, Stale and Image distinctions.
   In both packaging.inspect_image and deliverylocal.valid_image cover
   command scans, oversized individual payloads, NUL search, load_path
   ASCII and zero padding, component splitting and system_library checks.
   The 4096 command bound does not bound one name. Keep both validators
   and all existing command, signature, library and target rules. Include
   valid_icon tag iteration and bracket png_square framework calls.
   Preserve 512 MiB executable, 16 MiB icon and 256 KiB plist limits.

The checked delivery implementations must propagate the original
dd.Error past bool helpers, including read_install, loader and path
checks, before deriving a format or identity error. Keep the original
close/error precedence of finish_node and work_lock on unchanged paths.
On checked paths carry primary and cleanup through work_lock, open
failures, finish_node, read_leaf, verify_member, close_bundle_dirs,
inspect_tree, open_staged, inspect_staged and release_read_locked.
Record the first verify_tree or earlier failure immediately. Only while
clean run node_still_named in its original position, recording failure
as primary. Always close every acquired fd in reverse order. Only actual
release failures enter cleanup. Never return closed ahead of err or use
first_error(close_fd(...), ...) to collapse these fields. After any
failure including cleanup alone, skip all further forward validation,
lease and progress callbacks, including during release_close_read, lock
close, scratch frees and snapshot destruction. Preserve recovery in both
dd.Outcome decision and publication on cleanup failure.

### Mandatory physical observations

Split the forward tick wrapper at mutation. Charge for the attempt before
start and account separately for the fixed mandatory observations below.
Save return, errno, ownership, risk and actual progress immediately.
No tick, current, deadline, cancellation or exhausted forward allowance
can veto or delay these observations. Use a dedicated local stat path
with at most 16 attempts per required stat where EINTR was retryable,
one otherwise. No other retry. Account the work against the next forward
cut, including any crossed thresholds. A stop arriving during this interval
remains latched. Do not wait for permission to maintain cleanup evidence.

* After positive pwrite in source_copy_write, retain actual count and
  checked end offset even on a short write. Immediately fstat the held
  fd, allowing only prescribed size, mtime and ctime changes against
  node.stat via held_tree_stable. Save validated node.stat and physical
  offset **before** the zero-unit return check or source_copy_check.
  After fchmod do the same allowing only prescribed mode and ctime.
  An interrupted operation with ambiguous effects requires observation
  and reconciliation before any permitted retry. Preserve zero, hard
  error, impossible count and interrupted sync rules.
* On create keep the immediate mkdirat lookup and initial parent,
  held and named outcome stats contiguous where applicable. Preserve
  every capture_created scan, custody call and comparison as forward
  work. If denied before complete issuance, retain entry_may_exist,
  close acquired descriptors and fence unpinned creation. Never mint
  a cleanup pin from a stat. Once capture_create returns a valid pin,
  register ownership, complete source_copy_capture's fresh fd stat,
  type, mode, flags, owner, link, size, identity and uniqueness checks,
  save node.stat and reconcile source_copy_parent_changed before any
  forward veto. Likewise record actual unlink and reverse parent delta
  before containment continues.
* Failed or contradictory observation retains original pins, actual
  raw facts and uncertainty, never adopts a replacement. Fence Unknown.
  After a known outcome check local stop and all due checks before
  continuing. If stopped, no forward post or suffix. For example a
  64 KiB success of 128 KiB followed by expiry leaves a validated
  64 KiB file available to independently authorized containment.
  Preserve source_copy_edges and every .Containment current, identity,
  listing, reverse unlink, sync and close obligation after loss of
  forward current. If separate custody fails, fence and still close.
  A known partial length alone implies neither Unknown nor permission
  to remove. Lost replies remain Unknown even after clean removal.

### Deferred tools, sets and streaming transfer

Neither the held-set types and read_set_checked implementation nor a
production copy_candidate exists here. No callable API is specified
for them in this increment. Block both, retained-evidence opcode 6,
all engine bindings and live drain, wait and launcher integration on
reviewed capacity, exact Q correspondence and external continuity.

Treat the new evidence-binding proposal as **unapproved**. Require
independent authenticated argv, request and policy pins, full retained
stage and pre-first-read locked witness. Preserve original full candidate
creation evidence with Produced unchanged through Verified and Handoff,
and separate copy and durable destination history with Moved through
launcher. Include exact registration, generation, birth, complete stats,
signed times and nanoseconds, parent revisions, counts and zero tails.
Compare Terminal and Open projections independently. Neither v1 stamps,
equal bytes, clean wait nor a fresh stat reconstruct missing evidence.
Require protected acquisition, persistence, delivery, loss and teardown
cuts and exact Q coordination before any use. No new opcode, inherited
descriptor, self-authenticating child report or assumed atomic store.
Missing capability denies before launch, subsequent loss stops.

Use the same checks for trusted tool path walks and independent Named_Pin
hashing, operands, unaffected siblings, entitlements, helper and signature
inputs, archive and DMG measurements, preflight, actual launch rechecks,
post-tool reopens and remeasurement, local and mounted observers and
device association. Keep independent platform trust and read-only mount
rules. Preserve tool drain iteration checks, stdout then stderr then exit,
4096-byte alternating reads, 262144 per stream, overflow and exact EOF,
poll, stop, exact wait and post-reap group rules, including EINTR and
the five-second absence bound. Keep first cause, cancellation and signal
precedence, Not_Started binding, submission hints, interpretation and
uncertainty. After stop use only bounded teardown checks and required
custody observations. A blocked current cannot excuse a missed drain,
deadline or lost child.

Keep all held-set locations and both complete inspections per observation.
Use full original pins, no tickets, the sole Absence_Only candidate tool
DMG exception and Creation_Pin for copied DMG. First pass retains only
bounded sidecars. Second streams every member against original evidence.
Keep checksum size and LF, manifest and cask caps, engine_records before
and after cleanup, held_set_records, semantic verification and independent
launcher rederivation. Bracket fixed bounded in-memory record operations
including checksums, manifests, cask rendering, ticket and provenance,
approval frames and parser scans. A single already bounded pure operation
within the memory unit can remain whole. Sample between records. Never
insert a child Call inside a codec or pending exchange.

At Copy_Records first complete Candidate equality with Verified.set and
the existing current. Only then allow copy_candidate creation. For each
of the three pinned source forks stream positional blocks at most 64 KiB
into private scratch, with independent source hash, checked offsets,
EOF, source rechecks and destination creation evidence. Check after read
and before **each** separately admitted write, including completion of
a short block. Never write a stale buffer after denial. Advance source
hash once per positive read and destination offset only by accepted
bytes. Do not fetch another block until that suffix is complete. Require
exact totals, source stability, independent destination readback, full
engine_copy_distinct and engine_content_equal. Preserve sync and writer close gates.
Apply the same write discipline to checksum, manifest, cask and private
tool inputs. No interleaving a destination write inside a still pending
read word, no whole-DMG allocation or new copy shortcut.

Each Copy_Records destination retains its own creator pin, held fd,
parent baseline, validated last stat, committed byte offset (physical
progress only), pending source block and unwritten suffix. Apply the
same non-vetoable stat and parent reconciliation above to every create,
write and mode change. Record returned count even if validation fails,
advance trusted offset only on exact reconciliation. On denial discard
suffix without replay, preserve partial evidence for independently
authorized cleanup, and fence any doubtful name, sync or close. No
resumption after stop. Keep the original candidate immutable.

## Failure and ownership

read_tick and read_poll return engine_ok only on full success. Latch
engine_normalize of the first bad tuple, preserving Unknown and cleanup.
read_veto returns None on success and the saved non-None primary on
failure. At a bool or Held_File_Error
boundary unwind with false or Invalid and the **separate** stopped flag
and saved outcome. Consume that outcome before mapping the placeholder.
Never infer a stop from Invalid. Keep earlier local failures first and
merge the first cleanup independently. Preserve Held_File_Failure detail
on Cleanup, held_observer_error Mismatch to Pin versus source_copy_file_error
Mismatch to Stale, metadata and allocation errors, Cancelled, Timeout and
Authority. Preserve known IO or allocation Failed, uncertain effects,
lost acknowledgements and cleanup Unknown, engine_stop's actual boundary
versus invoked paths, critical post failures and launcher recovery. A
late refusal cannot undo a burn, dispatch, attachment, possible rename or
reservation. Preserve occupied Busy and quarantine an ambiguous destination.

Apply this merge at each checked adapter before its caller maps errors.

1. In checked Produce use the stable Source_Read_Owner._failure
   as the operation latch once that owner is initialized before source
   work. Bind only on a clean prefix. A prior session failure prevents
   entry. Keep the owner alive through the last borrow and propagate the
   final tuple to the session before destruction. Never reset on entry
   to another read. Other operations use their own stable session latch.
   source_read_fence, source_read_live and read_veto share that exact
   latch. Set stopped on veto and store the **full** normalized outcome
   before projecting to dd.Error. At source_read_locked join the returned
   dd.Outcome and latch once. A local failure stops callbacks at origin,
   so a later release cannot populate an earlier empty latch. With no
   veto map the real local error via source_read_failure, preserving
   malformed outcome and recovery branches. With a veto keep its status
   and primary. Merge cleanup and recovery in either branch before
   destruction and return, including faults during destruction. Use the
   same rule at stage comparison, copy gate, capture and final read.
2. Thread the same latch past held_file, held_observer, tree, metadata,
   source copy and future set adapters. On .Cleanup unpack detail.primary
   and detail.cleanup. Carry real primary through the site-specific map
   and actual cleanup as IO through Held_Tree_Failure. If stopped by veto,
   suppress only the placeholder primary, including detail.Invalid.
   At the outer Engine_Outcome join restore the saved status and cause,
   then merge tree cleanup, ticket scratch, observer destruction, fd
   close and containment errors in observation order. Never reconstruct
   status from the two dd.Error fields alone. In particular skip a
   zero-unit return tick after any local error even in a nested helper.
   On capture failure combine check.outcome, the latch, cleanup and
   entry_may_exist before returning source_copy_error's projection.
3. Keep first primary and first cleanup independently. Unknown is
   sticky. Any recovery indication, unresolved effect or cleanup failure
   forces Unknown. Normalize cleanup alone to primary IO at the engine
   boundary. Lost reply through delivery gives (Unknown, Authority, None),
   through held-file Invalid plus failed destroy (Unknown, Authority, IO).
   Timeout in verify_tree skips named postchecks and stays Timeout with
   clean closes, or (Unknown, Timeout, IO) on failed close. Local IO
   before release stays first. Assert these tuples independently.

Borrow checks, owner data, roots, descriptors, requests, original pins,
ticket scratch and immutable bytes synchronously with explicit lifetime
comments. No allocator reentry into the owner. Register each acquisition
before a check can fail. fdopendir success transfers listing ownership,
otherwise close the raw fd. Release owned handles once in reverse order,
workspace before metadata owner, never retry ambiguous close or unlock an
inherited description. Check allocation, growth, sync, close and free
errors explicitly. Move successful owners once and clear the source.
Use original allocator and exact allocation size through the last borrow.
Destroy partial files, trees, sets and snapshots, including on cleanup-only
failure. Publish empty on failure. Never edit named returns in defer.
Keep owned subsets, entry_may_exist and evidence for reconciliation.
Only independently authorized containment may remove proven scratch in
reverse order with fresh checks and sync or detach a proven device.
Fence all doubtful objects. No forward retry or second reservation.

## Refinement and acceptance still required

The only local argument is conditional on unchanged inputs and successful
resources. Splitting a positive prefix into ordered blocks preserves its
concatenation, incremental digest input and first unequal byte. A passive
veto truncates this work and publishes nothing. Check comparator, scan
and error parity independently. This proves no protocol refinement.
Only successful invisible local cuts with identical observations and
no pending obligation could stutter. A refusal, failure, cleanup or
physical change must remain visible.

Retain every actual current send/service/delivery, action start, physical
cut, observation, post, stop and cleanup in Q with its original occurrence
and return address. Poll preserves suspended facts. It cannot substitute
for an internal word. Hold E at requested until its actual completion.
Join once after the required post, or preserve the exact failed edge,
interruption or private veto. No additional E step or order follows from
the coverage list.

| Existing IDs | Required correspondence |
| --- | --- |
| 1, 40, 48 | Consume once after original validations, post only |
| 2–17, 19–26, 28–38 | Same Produce effects, including source 2/7/8, mount 33–35 and records 37–38 |
| 18, 27 | Distinct intent, 7, ack, renewal, spawn, observation, interpretation, 8, ack, engine interpretation, current, measurement and post |
| 39, 41–46 | Physical candidate close, fresh Verify records, image, mount 43–45 and reopen |
| 47 | Independent review, never the reconstructed prefix |
| 49–56 | Candidate then Copy at 49, image, mount 51–53, reopen, cask, seal |
| 57–59 | Exclusive move, parent sync, durable reopen with frozen post-move stats |
| 60–62 | Independent wait, launcher inspection, irrevocable reserve then final current and engine finish before release |

Keep terminal, retention, cleanup, decision and disclosure cuts separate.
The prior exchange design review permits model authoring only.
Exact Q integration and the evidence-binding proposal remain unapproved.
specs/desktopimageapproval.qnt is absent here. Require the exact Q
inventory, sequence tail and concrete expansion, control addresses,
guards, witnesses and product link L from the protocol. Do not silently
extend the quotient. In addition require a reviewed relation or separately
reviewed model extension for each of the following before production.

* Pending identity, partial frames and non-refilling exchange and
  non-child attempt counters through zero, timeout, cancellation, stop,
  mandatory teardown and independent containment.
* Exact physical offset, suffix, retained hash prefix, pre/post stats,
  interrupted sync, loss before observation and reconciliation. Q's
  old/new/occupied/unknown classification alone cannot justify continuation.
* Single-slot token replacement, precise return address and reacquisition
  after poll at unspent pre, renewedSpawn or delivered post. Preserve
  suspended outer work and prior spends without nesting another word.
* Clock high-water propagation, sampled age, unit and byte distances,
  deadlines, operation-bound bootstrap decisions and evidence delivery
  with service, commit, confirmation and loss separately observed.

Require invariant review, simulation, exhaustive safety, negative witnesses,
exact E/Q joins and independent production replay. Keep every unmatched
native result open with its complete row. No implication from two separate
passes to the product or from the proposal to verified continuity. Require a
reviewed Lean theorem and proof before any genuinely new exact algorithm.
Do not infer authentication, host exclusion or durability from replay.

* Require a call-site inventory through private checked bodies, importer
  visibility and dependency checks. Compare unchanged callers and checked
  success against independent Darwin stat, directory, metadata, byte,
  loader and digest oracles. Preserve drift at lease call two, source
  mode refusals, both metadata populations, offline readers and relocation.
* With test-only scripted clock, syscall and owner adapters drive every
  loop at first, middle, last, EOF and retry cuts. Include boundary minus
  one, exact and plus one for bytes, units, time, role limits and calls
  65535/65536/65537. Exercise equal clocks, regression, expiry during
  syscall and reply, endless EINTR with frozen time, short and impossible
  counts, unrelated entries, huge names, repeated aliases, drift during
  second pass, stopped sort and denial between read and write. Assert
  exact call counts, purpose, offsets, zero subsequent forward work,
  unchanged sentinels, all releases and no partial result.
* Challenge stale G, epoch, review, peer, scope, replay, missing renewal,
  poll after post, pending Call, revoke at spend, lost replies, unpinned
  create, partial write, critical tool outcomes and possible move. Pair
  each denial with allocation, sync, close and release faults. Kill each
  omitted-check mutant independently. Require successful complete journeys
  and negative prefixes through the actual checked consumers.
* Coordinator retains package and importer checks, safety, fatal bad
  memory, sanitizers, independent review and final integration. Preserve
  all existing formal and replay gates including 107 directed and 1000
  seeded desktopimage traces, exhaustive safety, six refutations and the
  separate full approval protocol obligations and exact E/Q joins.
  Require checked revision, complete log paths and final exit statuses.
  All implementation, host evidence, formal execution and tests remain
  open. This is a source-only design.
