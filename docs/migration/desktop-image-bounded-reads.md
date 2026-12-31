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

## Admission and resumption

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

## Typed seam and lifetime

In Darwin imagenative use package-private declarations. The following are
signatures for implementation. The two procedures in the binding are fixed
production adapters on the owner. Only test files instantiate scripted ones.

```odin
Read_Checks :: struct {
    data: rawptr,
    boundary: Engine_Boundary,
    local: proc(rawptr, Engine_Boundary) -> (u64, Engine_Outcome),
    poll: proc(rawptr, Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome),
    sampled, units: u64,
    stopped: bool,
    failure: Engine_Outcome,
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
read_set_checked :: proc(c: ^Read_Checks, parent, root: posix.FD,
                         material: ^Held_Set_Material, evidence: ^Held_Set_Evidence,
                         a: mem.Allocator) -> (Held_Set_Owner, Held_Set_Failure)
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

Factor each existing body once. For private checked variants of tree,
metadata, scan, copy and engine helpers prepend a required
`c: ^Read_Checks` to the existing arguments and keep results. Thread
the same borrow through Held_Tree_Walk and Held_Observer to the file
callback. Keep the existing ticket and ordinary front-door checks before
the common implementation. Keep uninstrumented entry points for unchanged
consumers with a separate compile-time policy in shared bodies. Never
select that policy on missing data. For the engine use private checked
bodies behind the same public entry points, binding from the production
composition root, with the same run and actual engine callbacks. No cast
of arbitrary Engine_Effects.data to a production owner. Use private
`engine_produce_checked`,
`engine_verify_checked`, `engine_handoff_checked`, `engine_finish_checked`
with exactly the corresponding arguments and results plus a leading
`checks: ^Read_Checks` (storage bound by the owner at each consumed
boundary). Both paths must execute the same engine transitions. Production
wiring and replay must exercise the checked path.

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
inspect_image_checked :: proc(bytes: []u8, t: Target, data: rawptr,
    proceed: proc(rawptr, u64, bool) -> bool) -> (Os_Version, Error, bool)
```

Last bool means completed inspection, including ordinary format refusal.
On veto return zero version, Image_Format and false. Check completion first
and propagate the separately saved veto. Require nonnil data and function
on checked paths. The bootstrap inspect adapter uses the launcher's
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
return before further forward work. Count **attempts**, including skipped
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
  limits. Reset units and sample time only on fresh successful current.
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
  Exhaustion stops even if terminal cannot be sent. For example the three
  maximum 512 MiB source executables alone take 12288 full 128 KiB writes
  and 24576 existing before/after copy checks, before scans, comparisons,
  short writes, admissions and other effects. A current per 16 KiB tree
  block would exceed the channel on that pass alone. Keep all required
  checks. Demonstrate actual complete call counts on feasible journeys.
  Large, slow or interrupted inputs can exhaust the budget. Never lower
  a size cap or assume all legal lengths can complete.
* These are cooperative bounds. No synchronous design bounds elapsed
  time inside one kernel call, allocator, framework decode, signature
  evaluation or descheduled interval. Bracket such calls, reject late
  success, retain independent owner deadline enforcement and containment.
  Never promise a wall-clock response without host evidence. Preserve
  mandatory exact reap even when forward time has expired.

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
On the checked path record a failed close separately even when a veto
caused unwinding. Do not let source_read_locked's owner failure branch
hide an earlier read failure by calling progress again during release.

### Tools, sets and streaming transfer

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

Project out local ticks, bounded block splits and scratch counters only.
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
Simple loop counters choose when to ask for an already modeled poll.
They confer no authority. Existing comparisons, incremental SHA-256,
sorting and checked bounds introduce no new exact algorithm. Require
ordinary differential tests for these refinements. If an actual start,
reacquisition, pending exchange, cancellation arbitration, resumable IO or
new recovery state cannot map to the reviewed lanes, block that binding
and separately review its invariant, Quint simulation, exhaustive safety,
negative witnesses and production replay before relying on it. Require a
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
