# Offline build, stage and original inventory

Design for [work-measure steps 2 and 3](work-measure.md#standalone-provisioning)
at `f7274a7ccef60569328eeeb952950804070ef315`. The invariant is that
handoff names the **same build held before stage creation**, the **same
nine objects observed empty at creation**, and the exact planned records
and payloads on both routes. A later matching digest cannot repair a lost
observation. All three locks cover construction and comparison. Only the
workspace lock ends at handoff.

Use private `#+test`, `#+build darwin`, `#+vet explicit-allocators` files
in [work_replay](work_replay), package main, enabled integration on Darwin
arm64 only. Use core, existing held-input primitives and dd value types.
No production changes, private delivery access, delivery writer, native
reader, test wrapper, Python peer, command, exchange or new import edge
into production. The only writes are exclusive offline creations and
checked teardown in the private fixture. Keep every restriction of the
standalone runner, including inherited parents, isolation, dry-run refusal,
zero starts and watchdog. Compiler words are inert bytes.

The retained `.riela/incoming/wexec85b.log` reports exit 0 for 0293 and
exit 1 for disabled. Its success covers original selection, twelve expected
rows, five seeds and cleanup only. Keep the complete selector, independent
seeded gate and later inventory recheck. No projections. This design does
not claim execution, review or acceptance of the incoming records pair.
Integrate and review that exact pair before dependent cuts. No surrogate
serializer or synthetic descriptor from its unit tests in a disk run.
The proposed files are `measure_records_darwin_test.odin` and
`measure_records_fixture_darwin_test.odin` in `.riela/incoming`.

## Owners and interfaces

Freeze declarations in `measure_fixture_types_darwin_test.odin` first.
Below, names are package-private, arrays use zero-based wire order and
`FD` means posix.FD. Use distinct enum types for root and node indices.
No sentinel index doubles as a presence bit.

```text
FRoot = enum { Workspace, Store, Source, Tools }
FNode = enum { Build, Stage, Build_Record, Bundle_Record, Seal,
               App_Image, CLI_Image, Storage_Image, App, Contents, Plist,
               MacOS, CLI, Main, Storage, Resources, Icon }
FParent = union { FRoot, FNode }
FSpec = struct { parent:FParent, leaf:string, mode:u16, seed:int }
FMeta = struct { tag:u8, digest:dd.Digest, length:int, raw:[4096]u8 }
FWitness = struct { id:dd.Root_ID, meta:FMeta }
FNames = struct { count:int, lengths:[4]int, names:[4][255]u8 }
FValue = struct { present:bool, path:Measure_Root_Path, stat:Retained_Stamp,
                  meta:FMeta, names:FNames, bytes:string, digest:dd.Digest }
FHandle = struct { fd:FD, owned:bool }
FHeld = struct { handle:FHandle, value:FValue }
FEntry = struct { node:FNode, attempted, created, proven, finished, fenced:bool,
                  parent_link_delta:u8, delta_known:bool,
                  handle:FHandle, empty, current:FValue, close_error:dd.Error }
FAnchor = struct { id:dd.Root_ID, path:Measure_Root_Path }
FPlan = struct { roots:[FRoot]FAnchor, records:Measure_Records,
                 build:[8192]u8, bundle:[1024]u8, source, tool:dd.Digest,
                 deps:[4]dd.Dependency, payload:[5]string,
                 argv:[dd.Role][16]string, argc:[dd.Role]int,
                 members:[8]dd.Member }
FInventory = struct { roots:[FRoot]FValue, nodes:[FNode]FValue }
Originals = struct { plan:FPlan, creation:[9]FWitness, captured:bit_set[0..=8],
                     seal:[558]u8, baseline:[7482]u8, inventory:FInventory,
                     ready:bool }
FSite = enum u8 { Invalid, Inputs, Records, Route, Listing, Metadata, Create,
                  Capture, Write, Mode, Sync, Build_Cut, Seal, Hold, Compare,
                  Encode, Unlock, Remove, Close, Free, Complete }
FIssue = struct { site:FSite, index:int, error:dd.Error, errno:posix.Errno }
FStatus = struct { first, recheck, cleanup:FIssue, record:Measure_Record_Status }
Observer = struct { allocator:mem.Allocator, roots:[FRoot]FHeld,
                    nodes:[FNode]FHeld, status:FStatus, active, ready:bool }
Fixture = struct { handles:Handles, allocator:mem.Allocator, seed:Measure_Seed,
                   roots:Measure_Roots, originals:Originals, observer:Observer,
                   initial, current:[FRoot]FValue, release, sentinel:FValue,
                   journal:[17]FEntry, used:int, first:[5]FHeld,
                   status:FStatus, active, ready:bool }
```

These are the step 2–3 fields only. Retain the later fields and interfaces
of [the parent design](work-measure.md#first-implementation-seams) for
their own cuts. FSpec.mode includes type, seed is -1 except for a payload.
FNames holds every immediate child (at most four per inventory directory).
Route scans stream separately. Empty directory listings,
nil directory data, unobserved values and zero-length just-created files
are distinct. Store issue index in the site's declared order (-1 for none),
raw errno immediately on syscall failure, first primary, first failed
recheck and first cleanup independently. Keep per-resource failures and
residual paths even after the first. A zero status alone never means success.

Allocate the large zeroed Fixture once at a stable address with the
explicit allocator. Never return or copy owners. The caller owns Handles,
the allocator and Fixture allocation through final release. Fixture owns
seed, roots, creator journal, first cut, Originals backing and embedded
Observer at distinct addresses. Roots borrows that exact seed. The
observer owns separate open descriptions and exact allocated strings
for file reads. Originals.inventory borrows those immutable bytes through
observer release, with all other evidence by value. First-cut reads own
separate copies. Plan payload strings borrow `measure_seed_bytes`, argv
words borrow validated spans in plan.build, member names borrow literals.
Journal bytes refer only to frozen inputs after comparison. The sentinel
value borrows literal `keep` after both independent reads. No retained
stack, temporary allocator, growing buffer or copied owning handle. Mark
borrows with lifetime comments. Keep scratch in checked caller allocations,
free with original pointer, size and allocator. No huge by-value temporaries.

Each line below names a file stem in `measure_<stem>_darwin_test.odin`.
Every procedure returns dd.Error unless shown. Use the same stem plus
`_fixture` for independent tests. File-private helpers stay private, including
all existing file-private roots, record, seed and selector functions.

```text
fixture_plan    measure_fixture_plan(^Fixture)
fixture_meta    measure_fixture_meta(FD, ^FMeta, ^FStatus)
fixture_route   measure_fixture_route(^FAnchor, ^FHeld, ^FStatus)
fixture_scan    measure_fixture_scan(FD, ^FNames, ^FStatus)
fixture_read    measure_fixture_read(FD, string, int, mem.Allocator, ^FValue, ^FStatus)
fixture_create  measure_fixture_create(^Fixture, FNode, string)
fixture_build   measure_fixture_build(^Fixture)
build_cut       measure_build_cut(^Fixture)
fixture_stage   measure_fixture_stage(^Fixture)
fixture_seal    measure_fixture_seal(dd.Root_ID, dd.Bundle_Pin, ^[9]FWitness, ^[558]u8)
fixture_publish measure_fixture_publish(^Fixture)
observe         measure_hold(^Observer, ^Originals, mem.Allocator)
fixture_verify  measure_fixture_verify(^Observer, ^Originals, ^FInventory)
fixture_wire    measure_fixture_wire(^FInventory, ^Originals, ^[7482]u8)
fixture_compare measure_fixture_compare(^Fixture)
fixture         measure_prepare(^Fixture, Handles, Case_ID, mem.Allocator)
fixture_drop    measure_fixture_drop(^Fixture)
```

Route opens a fresh anchor into empty owned storage. Its private traversal
keeps the ancestor chain through sampling and reverse validation. For a
later operation reopen and bracket that operation again. Scan fills a sorted
listing. Read takes the expected bytes and cap and retains its own exact
read. Create takes only the next permitted node and its checked bytes
(empty for a directory), derives the edge from the fixed layout, and
includes the empty capture. Hold takes a read-only pre-handoff Originals,
opens and validates the full set once. Verify rechecks it and fills a
disjoint borrowed inventory. Wire and seal are pure encoders, validating
inputs and writing only on complete success to disjoint empty outputs.
Compare includes a second verify and wire into separate scratch. On first
call it stores the initial inventory and baseline only after agreement.
Subsequent comparisons have read-only access to both. Reject
nil, aliasing, live output reuse, wrong owner and invalid order before
effects. Build up private storage, register every acquisition immediately,
publish once by readiness after all checks. On failure return no usable
view. Only the owner retains partial storage for diagnostics and unwind.
No succeeding recheck clears a failure.

## Order and working cuts

1. The eventual entry completes `measure_select` with MEASURE_DIRECTED
   and borrowed parents 3/4, both errors clear, matched and full reviewed
   rows. Selection never reaches provisioning. Component tests use their
   own private directories. `measure_prepare` accepts only a planned
   non-Invalid Case_ID. All six cases have identical steps here. The
   caller checks the full Fault with measure_plan_case independently. No
   existing candidate, nonce, policy or baseline substitution here.
   Call `measure_read_seeds(h.seeds, &f.seed, a)` then
   `measure_open_roots(h.root, &f.seed, &f.roots, a)` on 6 and 5
   respectively. Require active, ready, no primary/recheck/cleanup,
   roots.seeds == &f.seed, and workspace_lock.owned. Keep the dedicated
   lock acquired by roots continuously, including across stage. Never
   flock that description again, dup it, lend it, or unlock a shared fd.
2. A custody check means `measure_check_seeds(h.seeds, &f.seed)` then
   `measure_check_roots(&f.roots)`, checking both statuses, identities,
   paths and lock ownership. These already recompute exports and probe
   independent contention. Additionally check complete mutable listings
   and raw metadata. Roots deliberately skips ongoing Store and Workspace
   census. Begin with empty workspace, store containing only workspace,
   release P containing only the original 0600 sentinel with bytes
   `keep`. Freeze initial root, P and sentinel observations, keeping
   P/sentinel in separate fixture-owned FValues outside the four-root
   wire. Check custody before planning, after records, at first build
   cut, after publication and around final comparison. Stop on drift.
3. Plan takes `measure_root_route(&f.roots.nodes[k].path)` after length
   and terminator checks, for .Workspace and .Tools in that order.
   Use exactly the proposed
   `measure_records(workspace, toolchain, &f.seed, p.build[:], p.bundle[:]) -> (Measure_Records, Measure_Record_Status)`.
   Require `{.Complete,.None,0}`, retain all other statuses including
   one-based seed_slot on failure. Use only positive in-range build_bytes
   and bundle_bytes, build and bundle pins and tree. Rehash both prefixes.
   Bind plan anchors to .Workspace/.Store/.Source/.Tools handles and pins
   to source_pin, tool_pin, dependencies and MEASURE_SEED. Check all
   paths including generated suffixes before creating anything here.
4. Build creates `build-112233445566778899abcdef01234567` 0700 under
   workspace, then noko-app, noko, noko-storage from seeds 0,1,2 at
   0755, then build.record 0600 from the exact build prefix. Sync files,
   build directory and workspace. Require no stage or metadata yet.
   This and its checked teardown are a runnable increment.
5. Build cut follows [`_build_cut`](private_copy_fixture.py). Open a
   new box and four files under independently retraced workspace, in
   order box, build.record, noko-app, noko, noko-storage. Require exact
   listing, modes, distinct identities matching creation, raw metadata,
   full stats, paths and all four byte comparisons with 128 KiB cut cap.
   Recheck box and edges after reads. Retain all five descriptors and
   values unchanged. No stage call until complete. Never rebase this cut.
6. Stage creates `stage-99aabbccddeeff001122334455667788` 0700 under
   workspace. Use the table below in sequence, capturing **all nine**
   immediately, including App and the three inner directories. Finalize
   each directory mode before children. Write bundle.record 0600 last
   inside stage from the exact bundle prefix. Sync descendant directories
   bottom up, stage and workspace. Recheck first cut, creations, plan,
   listings and bytes before publishing. Test this cut with seal absent.
7. Publish requires all nine presence bits exactly once. Encode the seal,
   create `stage-metadata-99aabbccddeeff001122334455667788` directly
   under Store last, exclusive 0600, write, chmod 0400, sync, checked
   close and sync Store. Reopen independently and verify the entire
   file. No temporary name, replacement, receipt, adoption or retry.
8. Call `measure_hold(&f.observer, &f.originals, a)` inside prepare
   while locked. Compare, check custody, then call
   `measure_unlock_workspace(&f.roots)` exactly once. It checks roots
   and closes only the dedicated lock fd. Require success, lock ownership
   cleared, Store and P still held. Repeat custody, full mutable census
   and deep comparison without reacquiring workspace before publishing
   ready. The observer passed onward is this same observer. Never open
   another to replace it. Finalize Originals only once. Later checks
   compare to it, never update it.

### Bounded descriptor operations

Follow [the oracle](private_copy_oracle.py) and the existing roots and
held-input patterns. No blocking lock, path-based creation, recursion,
ambient cwd traversal, inherited offset consumption or unbounded retries.

* Use the isolated [descriptor census precedent](child-custody-fixture.md)
  with a host-proven finite ceiling at most 4096 and no higher inherited
  descriptors, including after any earlier limit lowering. Validate soft
  and hard limits and scan the whole guaranteed range with F_GETFD,
  requiring EBADF for vacancies. Do not lower or raise limits to pass.
  Account for 0..6, five seed files, twenty owned root children, seed
  parent and workspace lock = 34. Add six creator directories, five
  first-cut handles and 21 observer handles = 66 retained before unlock,
  65 after. No persistent file writers. Serialize temporary operations.
  Budget additionally one route chain of D+1 descriptors (D components
  of longest legal path), one scan, one file, one contention probe and
  one spare for reopen. Preflight checked headroom against the actual
  soft limit and census. No fixed smaller path-depth cap. Refuse on
  insufficient headroom, EMFILE or ENFILE. Record peak and verify the
  exact surviving set, identities, flags and applicable offsets after
  each cut and unwind. All new descriptors CLOEXEC.
* Absolute paths are canonical UTF-8, no Cc, shorter than 1024 bytes,
  single nonempty components of at most 255 bytes, no dot, dot-dot,
  slash inside a leaf or embedded NUL. Terminate explicitly. Reopen
  from / one component at a time read-only, NOFOLLOW, DIRECTORY,
  NONBLOCK, matching exact raw spelling and F_GETPATH at every edge.
  Hold ancestors for the route operation. Compare no-follow fstatat
  before open to held fstat and repeat path, spelling and named/held
  comparisons in reverse after use. Check both original handles and
  fresh routes before and after each cut and mutation, including all
  affected ancestors and siblings. Only fixture-owned descendants
  require fixture device and ownership. Preserve root ancestry and
  disjointness, including seeds, P and exports. No alias by spelling,
  case folding, normalization, mount substitution or identity.
* For each scan independently open "." under the held directory,
  check identity and stable pre/post stat. Transfer ownership only on
  successful fdopendir, then closedir once, otherwise close once.
  Clear errno before readdir, require real EOF. Validate record length,
  d_namelen, termination, valid raw leaves and matching inode, at most
  one each of dot and dot-dot. Allow up to 250000 non-dot entries for
  route spelling, requiring one exact match. For fixture listings stop
  on the first extra, missing or duplicate name. Bound calls by count
  plus two dots and EOF, sort by unsigned bytes. No dup-based scan.
* Use the existing eight-attempt EINTR ceiling per retry-safe operation
  or progress point. Bound transfer loops by remaining bytes, checked
  offsets and positive progress. Never replay ambiguous mutations,
  close, closedir or acl_free. Save uncertainty and fence. Use exact
  bounded pread from zero plus a one-byte EOF probe, chunks at most
  256 KiB, reject early EOF, growth, zero write and impossible counts.
  Check lengths before allocation, arithmetic, casts and slicing.
  Preserve dd.MAX_RECORD_BYTES, dd.MAX_IMAGE_BYTES, 256 KiB plist and
  dd.MAX_ICON_BYTES, exact seal length and tighter reviewed seed sizes
  and 1..131072 short schedule. Record storage sizes are capacities for
  this plan only. Keep the finite outer watchdog.

### Empty capture and mutation checks

Reserve the next journal slot before any syscall that could create. Verify
held parent chain, both listings against the completed prefix and exact
ENOENT by no-follow lookup. Use mkdirat 0700 then named stat and openat
for directories, openat RDWR|CREAT|EXCL|NOFOLLOW|NONBLOCK|CLOEXEC
0600 for files. Mark attempted before, created on success, register fd
before any further failure. Never infer absence from a failed open.
Require fresh nonzero (device,inode) on workspace device, distinct from
every previous creation, roots, sentinel, exports and seeds. Check exact
empty mode including type, euid, flags zero, two links and empty scan
for directories, one link and size zero for files. Match full held and
named stats and F_GETPATH before and after metadata. Mark proven only
with unambiguous creation and matched identity. A gap after mkdir,
ambiguous failure or replacement leaves an untrusted residual.

Save empty evidence **before** writing, chmod or adding a child. Copy
the nine independent witnesses from this point only. No recapture from
the finished stage. FNode indices, journal order and role order differ.

| witness | node index | held parent | literal leaf | final permissions | seed |
|---:|---:|---|---|---|---|
|0|8|Stage|Noko.app|0755|—|
|1|9|App|Contents|0755|—|
|2|10|Contents|Info.plist|0644|3|
|3|11|Contents|MacOS|0755|—|
|4|12|MacOS|noko|0755|1|
|5|13|MacOS|noko-app|0755|0|
|6|14|MacOS|noko-storage|0755|2|
|7|15|Contents|Resources|0755|—|
|8|16|Resources|NokoAppIcon.icns|0644|4|

Require a checked full write, fchmod to exact final mode and fsync.
Compare held and named before and after each operation, reread bytes
and EOF, close each file once and verify by fresh reopen. Retain creator
directory handles. Sync immediate parent after child publication.
Track only explained differences in current, preserving empty forever.
During create only the immediate parent can change size, mtime, ctime
and links (+1 for directory, unchanged or +1 for file, checked widened
and remembered for inverse removal). Require exact new listing. During
file write allow that file's exact size progress and mtime/ctime, during
chmod allow only intended permissions and ctime. No other changes,
including raw provenance, ownership, birth, generation, sibling or
ancestor changes. No deltas during observation. Update the affected
current value only after verified comparison, including parent roots.
Store and workspace have distinct expected changes. P never changes here.

For every fixture observation compare Retained_Stamp fields individually
including signed seconds and nanoseconds for modified, changed and created,
excluding atime. Require Darwin LP64 field widths and offsets as in
[`_DarwinStat`](private_copy_oracle.py), device interpreted as unsigned
32-bit bits widened to u64, nonzero inode, positive links fitting u16,
nonnegative size, exact type and permissions, euid, stable gid, flags
zero and stable generation. Never convert times through float or total
nanoseconds. Check 0 <= nsec < 1000000000. Match retained_stat's
no-follow behavior. Use a separate errno-preserving absence probe since
retained_stat collapses ENOENT, ELOOP and ENOTDIR.

Sample metadata twice inside stable stat brackets. For extended ACL
require null/ENOENT or empty first entry (-1/EINVAL and nil), always
check acl_free on nonnil. For each sample query flistxattr size and
exact return with flags 0 and SHOWCOMPRESSION (0x20), each bounded by
len("com.apple.provenance")+1+128. Require well-framed unique nonempty
NUL-terminated names, identical sets, only optional com.apple.provenance.
Probe missing with fgetxattr at position zero and require -1/ENOATTR
(93). For present require size 1..4096, exact read and repeated size.
Compare presence, length and every raw byte twice and across routes.
As in [stamp](offline_reader_files.py), absent is tag 1 and 32 zero
bytes. Present is tag 2 with nonzero SHA-256 of
`"NOKO-PROVENANCE\0" || u32LE(length) || raw`. Reject all other pairs,
including zero initialization. No xattr writes.

## Independent original and wire comparisons

Use [`_hold_source`](private_copy_oracle.py) for the order. Open four
new anchors from / in workspace, run owner, source export, toolchain
export order. Independently walk export files and exact directory sets
against MEASURE_SOURCE_FILES and MEASURE_TOOL_FILES, read their literal
bytes, and compare the checked roots snapshot and ordered dependency
values to independently pinned plan values, including the Hako length
prefix. Recheck anchors at both ends. Require workspace listing exactly
the two boxes, Store exactly workspace and seal, build exactly its four
leaves and stage exactly Noko.app and bundle.record. Check every inner
listing from literal parent edges. Keep the four anchors and 17 fresh
node handles. Open boxes, records and seal, then app subtree and role
files. **Store** in FNode order 0..16, with roles App, CLI, Storage at
5..7 and the table above at 8..16. Never traverse a directory by a
compound child path. All 21 IDs must be distinct. Repeated observations
of the same logical object must match its original ID.

For each of the eleven files retain actual bytes. Compare to the
independent plan, creator evidence and both fresh named and held reads.
For stage rows 0..7 require nil data at 0,2,6 and exact nonempty data
at 1,3,4,5,7. Compare role images with their corresponding stage files
and seed separately. Keep the original Python payload structure and
canonical icon checks as independent gates. Exact pinned bytes bind
these five inputs here. Do not introduce a second Mach-O or PNG parser.

Use a bounded independent forward cursor in
`measure_fixture_records_darwin_test.odin` with
`measure_fixture_records(^FPlan, string, string) -> dd.Error` on the two
actual prefixes, following [read_build_record and read_stage_record](check.py).
Use it first on planned bytes to bind argv spans once and later in
compare-only mode on disk through a separate read-only
`measure_fixture_check_records(^FPlan, string, string) -> dd.Error`.
Never retain disk spans in the plan. Require exact consumption and full
pin hashes, exact magic, generations, version, 93 above floor 90,
revision, snapshots, release mode 2, darwin_arm64 and all four named
dependencies in order. Independently compare all 15/16/15 words with
[fixture_vectors](test_offline_source_readers.py), including vet lists,
spaces, literal -o:speed, historical .build- output and CLI-only define.
Apply check.py's per-word bounds. Check role member after each vector,
bundle's build digest, version, number, count eight and every ordered
member against the literal layout, measured lengths and SHA-256. Directory
length and digest are zero. Hash the tree using u32-length-prefixed
`noko-desktop-tree/v1`, u32 count and exact member wires (blob path,
three u32 fields, u64 length, digest). Compare to both final tree and
plan. No production codec or writer's private helpers for this check.

Use the following byte offsets, all integers big endian except within
the provenance hash. ID is u64 device followed by u64 inode. Pin is
16 generation bytes and 32 digest bytes, both nonzero. Witness is ID,
u8 tag and digest. Check inputs before encoding, including consistency
of raw metadata and stamp. Never dump native structs.

* Seal [0,21) is `NOKO-STAGE-METADATA\x00\x01`, [21,37) workspace ID,
  [37,85) bundle pin, [85,526) nine 49-byte witnesses in capture order,
  [526,558) SHA-256 of the preceding 526 bytes. Independently parse
  actual seal as in [read_creation](check.py). Match every slot against
  both original capture and observed nodes 8..16, raw provenance against
  capture separately. Check exact bytes even if the checksum is valid.
* Baseline [0,4160) is four ID plus canonical path blocks, each path
  right-zero-padded to 1024 without length. [4160,4208) build pin,
  [4208,4256) bundle pin, [4256,4814) actual checked seal,
  [4814,5255) original nine witnesses, [5255,7482) 17 node records.
  Each 131-byte node has ID at 0, u16 full mode at 16, u32 uid/gid at
  18/22, i64 size at 26, u64 links at 34, i64 seconds and i64 nsec
  pairs for mtime, ctime and birth at 42/58/74, u32 flags/generation
  at 90/94, tag at 98 and digest at 99. No listing, raw xattr, fd,
  pointer or trailing bytes in this representation.
* Compare first-cut slots to inventory nodes **0,2,5,6,7**, reopening
  and rereading originals and checking every field, raw metadata,
  listing and byte. Check all 17 against journal final observations by
  node, independently of creation order. Build original wire once from
  the first validated observer inventory. Repeat deep checks with fresh
  paths and held handles, compare full typed inventories including fields
  absent from wire, and independently compare each wire span with the
  corresponding observed fields using fixed offsets. Require second
  encoding byte-equal to the original, also across unlock. Never accept
  a self-round-trip as independent evidence.

Handoff borrows original anchors, pins, bytes, bundle description,
observer and build cut through later close, immediate and delayed
rechecks and teardown. Step 4 alone owns local.baseline_decode against
external roots/pins, native inspection and both encoding comparisons.
No inspected value replaces the original. Keep all later observations,
admission, authorization, engine work and controls separate. No W or E
transition, coverage, acceptance or post-authorization behavior here.

## Failure and release

On any failure stop forward calls immediately, latch failure and withdraw
all ready views. Preserve the first failing site and forbidden suffix,
including whether a mutation may have happened. Attempt safe residual
observations and independent cleanup even after a prior error. Return
primary, otherwise recheck, otherwise cleanup. Reject a missing required
observation. Close and free errors count even on an otherwise clean run.
No deferred edits to results, retries of close or success-only cleanup.

Use measure_fixture_drop for partial construction and ordinary teardown
after the last borrower. Release observer resources in reverse acquisition
order, then first cut, then journal in reverse creation order. Invalidate
views before freeing bytes. Under retained custody revalidate every
ancestor, held parent, named leaf, identity, type, link safety, raw
metadata and expected membership before unlinkat or AT_REMOVEDIR.
Require empty directories, exact inverse delta, absence and parent sync.
Use the original creator handles for directories. A known partial file
needs proof of its actual partial state and identity. Fence anything
uncertain, its dependent ancestors and suspect branch, record the path,
never recurse, repair, retry, adopt, or remove an unrelated entry.
Never remove anything in P as part of stage teardown.

Store and P locks outlive owned teardown. Before releasing roots, return
workspace empty and Store to its initial listing if safe. Keep the
outer Fixture owner (measure_fixture_drop) responsible for step 1 removal under
custody. It must snapshot proven root edges before release, remove only
proven creations in reverse dependency order under held parents, retain
the lock handles through removal and leave unknown partial root output
fenced. In particular, measure_release_roots closes descriptors only,
and a failed measure_open_roots can already have cleared its handle
array. Never reconstruct ownership from surviving names. On pre-unlock
failure leave the dedicated lock to roots release. Call
`measure_release_roots(&f.roots, a)` before
`measure_release_seeds(&f.seed, a)`, checking returned and latched
errors. Caller closes inherited parents once at their own boundary.
Make drop safe on zero, partial and released owners, clearing ownership
before terminal operations. Preserve diagnostics outside cleared storage.
No workspace reacquisition in this slice.

## Independent acceptance plan

Integrate small working cuts in dependency order. After types, separate
writers can implement metadata, route/scan, bounded file IO, record
comparison, pure seal and pure wire with separate literal tests. Next
exercise creation and reverse release on one private node, then build
and first cut, then nine captures, then publication. Observer and
comparison tests can use hand-built trees independent of the publisher.
Join prepare last. Each cut must exercise real operations through its
own stop and unwind. No stubs returning success or incomplete dispatch.

* Preserve both records known answers including 2014/751 bytes for
  `/fixture run/run owner/workspace` and `/fixture run/toolchain export`,
  7702/751 at the 939/1018 path vector and tree SHA-256
  `b7a36d97a9ac46651bedcaa77d8b82b8cd3250d6c4c6415e2b72171bd461d174`.
  Keep path, seed, overlap and sentinel-tail refusals. For real disk
  runs provision the five reviewed files through the real seed reader.
* Before accepting encoders, independently freeze complete literal hex
  vectors from [`_capture`, `_publish_stage` and `_inventory`](private_copy_fixture.py)
  layouts using synthetic stat tuples and [oracle](private_copy_oracle.py)
  order. Use the first records vector, workspace/store/source/tools
  paths under `/fixture run`, device 0x01020304, root inodes 1..4 and
  node inodes 0x100+i. Use uid 501, gid 20, generation 7+i, flags 0,
  exact file lengths, directory size 96, file links 1 and directory
  links 2 plus direct subdirectories. Use timestamp pairs (-2,999999999),
  (3,4), (5,6). Alternate absent on even node indices and present raw
  `00 ff 41` on odd. Thus witness 0 starts
  `0000000001020304000000000000010801` then 32 zeros. Include a second
  all-absent vector and independent 1/4096-byte provenance limits.
  Freeze expected hashes, seal bytes, node bytes and all 7482 bytes
  outside the implementation under review. Compare every byte and
  boundary, never generate goldens from the Odin writer or run Python
  as a peer. These vectors and their independent review remain due.
* Mutate one input at a time. Exercise occupied generation, wrong
  parent, path alias, swapped ancestor before/after open, same bytes
  new inode, held-only and named-only drift, hardlink, symlink, FIFO,
  foreign device, unexpected child, directory offset, malformed dirent,
  ACL, flags, hidden xattr, unstable raw bytes, size probe race and
  nanosecond-only drift. Change the build between cuts, each seed,
  role, word, member field, record tail and tree. Drop, duplicate, swap
  or delay each creation, change empty mode or add data before capture.
  Mutate workspace ID, pin and each seal field with recomputed checksum.
  Mutate every inventory field separately including padding, signed
  times, missing presence, raw-only changes and swapped valid records.
  Require the intended first mismatch and zero later forward operations.
* Exercise allocation failure at every acquisition, low fd headroom,
  stray high fd, contention loss, interrupted and short IO, malformed
  EOF, failure just after each creation, chmod, sync, close, closedir,
  ACL release, unlock, teardown substitution and simultaneous primary
  and cleanup faults. Check residuals, balanced handles and allocations,
  exact contention before unlock, workspace availability afterward in
  a separate control, and continued Store/P contention. Fault seams
  may force failure or shorten real transfers only. Independently check
  the resulting tree, stat tuples and bytes at each cut under custody.
* Coordinator retains scoped checks and vets at -o:none, package and
  importer boundaries, fatal bad-memory tests, safety, ASan and TSan
  where applicable, mode/source checks, isolated real offline controls,
  independent review and final integration. Preserve all
  [existing gates](work-replay.md#controls-and-acceptance), bounds,
  proofs, refutations, replays and mutations. Record exact checked
  revisions, pins, host, case, cut, site, expected and actual, residuals,
  final exit status and complete log path for each check. Missing or
  incomplete evidence stays open.

This is straight-line test provisioning and comparison of existing
formats. No new state machine or exact algorithm is proposed. If a new
machine becomes necessary, require a reviewed Quint invariant, simulation,
exhaustive check, isolated refutations and current replay before credit.
A genuinely new exact algorithm requires a reviewed Lean theorem and
proof before implementation. No verification ran for this design.
Implementation, vectors, checks and review remain open. W accepted=false.
