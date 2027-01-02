# Independent Darwin consumer through Private_Copy

Design for [cut 4](../../docs/migration/desktop-image-copy.md) at
`44c4817c6a2daaef440dab0a494e0fb1b2e2bcad`. The incoming source
composition review approved cut 3 at that revision only. Recheck bindings
if those inputs change. Cut 4 requires its own independent review.

**Invariant.** In one uninterrupted private run the five byte streams from
each locked read, the independent unsigned walk and both named trees agree
at the exact eight member paths. The two app roots and all descendants are
distinct creations. Original identities, sealed evidence and bytes survive
denial, interruption, the next boundary and delayed observation. Any failed
sample stays failed. The furthest permitted successful effect is Private_Copy.
The positive engine test requires a refusal.

## Executable boundary

Proposed files relative to this directory, all test-only.

* `private_copy/driver_darwin_test.odin` in package `private_copy` uses
  `#+test`, `#+build darwin` and one `@(test) private_copy_case :: proc(t: ^testing.T)`.
  Import `../../../odin/desktopimage/native` (n), desktopimage (di),
  desktopdelivery (dd) and desktopdelivery/local (local) at the same depth
  from odin. Use the existing Odin test runner, no main or shipping command.
  As in scripts/mutation_unit.py, the coordinator builds with
  `odin build tests/desktop_image/private_copy -build-mode:test`, repository
  modes, vets, `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` and private
  `-out:`, then runs the absolute binary with `-tests:private_copy_case`
  once per case with inherited fixture descriptors. Require one test and
  the complete case transcript. Missing input fails, never skips.
* `private_copy_fixture.py` owns setup, foreground child, test expectations
  and comparison. Expose
  `run_synthetic_case(driver: Path, base: Path, case: Case) -> CaseEvidence`
  to unittest discovery in `test_private_copy.py` and
  `run_real_case(driver: Path, delivery: Path, base: Path, reviewed: check.ReviewedExport, icon: bytes, case: Case) -> CaseEvidence`
  to the coordinator. Case selects one frozen table row by ID, fixing
  synthetic/check/release, direct/engine, PATH variant, fault owner,
  operation, step, one-based occurrence, subject, delta and expected
  evidence before launch. Reject unknown or cross-mode rows on both ends.
  Real rows require all real inputs and allow only ordinary bindings,
  denial, cancellation and the deliberate stop. No fixture selector in
  production or new public CLI.
* `private_copy_oracle.py` owns read-only observations with no driver,
  launcher or fixture-builder imports. Keep check.py and offline_reader_files.py
  byte-for-byte unchanged. Import those exact local modules unambiguously,
  avoiding the command consumer's other check.py. check.py is a library,
  not the proposed CLI in the original release plan.

The [walk](../../odin/desktopimage/native/source_walk_darwin.odin),
[projection](../../odin/desktopimage/native/approval_records_darwin.odin),
passive codecs, engine types and engine_produce are accessible from the
importer. No bridge needed for the functional path. Use public typed
results, including explicit `n.Engine_Outcome{.Complete, .None, .None}`.
engine_ok, engine_refuse, engine_input and the walk_fixture_* builders
are private or file-private. Do not access underscored state, reuse test
vectors as authority, import a main package, duplicate the reader, copy,
walk or cleanup, or change visibility. Keep white-box assertions in the
owning tests. Only if essential for an otherwise unobservable fault, propose
a separately reviewed package-local `#+test` Darwin test in the owner,
with private assertions only. It cannot expose file-private symbols from
another file or create a syscall injection facility by itself.

## Step 2 scope and frozen case

Bind this revision of the design to the passive inventory and oracle at
`de93073c0274072fd744d02147ca0d311433c629`. Use the
[origin and value rules](../../docs/migration/desktop-image-evidence-binding.md)
for comparison only. The test launcher is the sole fixture writer. Its
independent observations precede any test grant. No active Q exchange,
profile registration, Burn, supervision, real approval or operational
launch belongs here. All real journeys below remain separate gated work,
including writer exclusion, authenticated custody and long-read progress.

Split implementation at the existing fixture socket. The Darwin test
worker handles only bounded framing, passive inspection, projection,
borrowed callbacks and reporting. Python owns the private inputs,
independent wire expectations, event plan, observations, logs and wait.
Keep the oracle read-only. First integrate **case 1** only, synthetic
Release record, direct route, empty PATH, ordinary short images, no
fault, fresh spaced roots and one 0600 sentinel `(b"sentinel", b"keep")`.
Use native host metadata as found. Require the complete direct sequence
through one unsigned walk, explicit containment, close, EOF, wait and
delayed deep comparison. No engine, keychain or tool call in this row.
A passive round trip alone earns no copy credit. Keep engine stop, decoy,
fault matrix, both metadata populations and real runs as distinct rows.

Freeze before spawn the nonzero u32 case ID, attempt, fixture inputs,
roots, pins, expected bytes and rows, route, mode, PATH, fault tuple,
first rejecting site, outcomes, remaining names and full ordered
`Transcript(attempt, case, kinds, events)` including nested repetitions.
Derive counts from the reviewed call sites and known lengths under the
row's IO schedule, never a learned worker trace. Include every control
and both entry and return events within the oracle's 2 × 46909 event
limit. Precompute projected size and part count from fixed widths and
planned strings without issuing G. Bind fresh measured IDs and clocks
by independent predicates at their cuts. An unplanned retry or short IO
cannot silently extend the plan. Preserve its actual effects and fail
that row. Exercise such schedules separately. Never trim a legal input
or skip a sample to fit a budget.

For case 1 require each of the five measured files to fit one 128 KiB
write, one 1 MiB comparison and one 256 KiB data frame. With full
progress and no retry, freeze this sequence of request kinds. Powers
denote repetitions. P is ceil(projected body length / 262144).

```text
1 2 2 3^P 4
(5^6 5 6 7^5) (5^6 5 6 7^5)
5^152 5 6
5^39 5 6 7^5
8^33 9
```

Each trailing single 5 is an explicit direct current after native return
before observation. The four kind-6 bodies are source 1, source 2,
empty disk-only marker and walk 3. Record native return before any
adapter veto. The disk-only reply waits for observe_copy. For streamed
views validate the header before acknowledging it, then validate each
chunk before its reply. End the iterator at the exact planned count,
hold the last reply through complete comparison and reject surplus
frames by the next expected kind. Check containment and close before
the final report. Require 15 data and 249 + P control pairs.

* Copy has two gate samples, five hashes, one parent sample, eleven
  captures with five each (outer checks around three metadata callbacks),
  ten write, eighteen chmod, twenty-four sync, fifteen file readback and
  twenty-two reopen samples. Interleave by slot as in
  [source_copy_create](../../odin/desktopimage/native/source_copy_darwin.odin).
* Walk has eleven opens, thirteen rechecks (one after opening, two
  per file, one after measuring and one after final read), five byte
  comparisons, two gate and six final read samples, then two exit checks.
  Containment separately checks each of eleven reverse removals once
  before unlink and twice around parent sync. None spends a new grant.

## Real inputs and lease

Only the coordinator may provision and run these cases on an isolated
Darwin arm64 host. Resolve the checkout build root per AGENTS before
changing HOME. Use a private 0700 run directory with spaces, private HOME,
XDG and TMPDIR/TMP/TEMP, C locale, no inherited loader settings, denied
network and no personal state. Reject even empty NOKO_PACKAGING_DRY_RUN
before sanitizing. Exercise empty PATH and a separate recording-decoy PATH
with zero starts. Use absolute reviewed binaries. Permit only the approved
offline fixture and delivery build chain. No signing, credentials, keychain
lookup, Apple release tools, payload launch, relocation, installation or
release. Never execute the image argv described below.

1. Hold a single non-reentrant outer guard for the entire case. Use
   `with OfflineRun(delivery, base) as run` from
   [offline_launcher.py](../../odin/cmd/noko-desktop-delivery/offline_launcher.py).
   Retain its run_fd flock, workspace_fd, install_fd and both build_fds.
   Its per-method lock does not serialize an outside child. Exclude all
   competing operations. Lock a separate private release parent exclusively
   and nonblocking before build, outside run, inputs, profile and install.
   Keep both leases through child exit, delayed reread and containment.
2. Require an independent reviewed offline export manifest with revision
   provenance, prepared dependencies and SDK/compiler, paths and root IDs,
   complete snapshot hashes, VERSION, floor and selected positive u64,
   Soko revision, ordered component digests, template and synthetic artwork
   pin. Verify before build using check.inspect_export with ExitStack and
   DarwinMetadata.no_acl plus the external review. Keep all snapshot limits,
   including the Hako length prefix. No expectations from generated records.
   Pass canonical paths and lowercase hex strings to
   `run.configure_build(source, toolchain, source_digest, toolchain_digest, revision, minimum_build_number=floor, release=release, fixture_versions=False)`.
   Call `run.review_icon(icon, reviewed.icon_digest.hex())` once.
3. Use `run.invoke(["build","--version",version,"--build-number",str(number)], authorize=True)`,
   then `run.invoke(["stage","--build",build_pin], authorize=True)`, then
   `run.invoke(["inspect","--bundle",bundle_pin])`. Each returns
   (code, stdout, stderr). Require clean zero exit, empty stderr, one LF
   terminated JSON Output within 256 KiB, exact types and keys per
   output_darwin.odin, no duplicates, nonfinite numbers or trailing data.
   Match verb, ok, Allow, primary/cleanup None, no recovery, version and
   number. Take the nonzero lowercase 32:64 hex build pin from build and
   bundle pin from stage. Require identical bundle pin and nonzero 64-hex
   tree from inspect. Keep delivery's own FD map, nonce and grants separate.
4. Interleave the inventory cuts below with step 3. Recheck the first
   inventory on both sides of delivery inspect. Before forming
   R have the test child call `local.workspace_open(fd, id) -> (Workspace, dd.Error)`
   for workspace and run, `local.workspace_bind_stage_metadata(&ws, &store)`,
   then the passive inventory below and `local.inspect_staged(&ws, bundle_pin, allocator) -> (dd.Bundle, dd.Outcome)`.
   Require Allow, Unchanged, both errors None, build digest, version,
   number, tree, icon and all eight rows matching independent observations.
   Delivery JSON omits rows. Check both workspace_close results, workspace
   first. Keep the inspected bundle through projection and engine, delete
   its owned version once with that allocator. Do not hold a work lock
   across the subsequent reads.

Run separate fresh journeys. Default Check must inspect successfully.
Decode actual mode 1 and vectors with word 13 (zero based) `-o:none`.
Require check.observe_source to reject specifically at "release build mode"
before and after. Independently finish the stage, evidence and build
comparisons using the individual reader functions below because that call
stops early. Still supply Release expectations to production. Require
Build_Argv Refused/Pin/None from release_match_build, nil source, no
keychain, scratch or subsequent work. Only the separate
`ODIN_CHECK_RELEASE=1` run with release=True, genuine mode 2 and
`-o:speed` can satisfy real positive coverage. Never patch a record to
simulate this run.

## Launcher inventory before any grant

1. Under the outer run and parent leases, freeze the build box, record
   and three role images immediately after build, **before stage**.
   Retain named and held stats, raw metadata, listing and exact bytes.
   Immediately after stage publication, before inspect or another
   invocation, acquire the complete Python `hold_source` below using the
   independently computed stage tree (compare inspect later). Compare
   its build subset to those five originals. Take each launcher snapshot
   under an independent no-follow reopen of workspace "." with matching
   ID and exclusive nonblocking flock. Release that work lock before
   any native operation. Keep all original handles and both outer leases
   until after delayed comparison. Apply the same cuts between synthetic
   writes. Separate empty creation pins from stable post-publication stats.
   No late acquisition can repair a gap in writer custody.
2. Python independently serializes the first held Baseline, using
   `roots`, `nodes`, original seal from `sealed_files` and the checked
   creation observations. Match paths and roles explicitly. Never use
   worker bytes, Open, projected expectations, a Release_Source or
   inspection output to construct or refresh it. The exact big-endian
   [passive value](../../odin/desktopdelivery/local/release_source_darwin.odin)
   has these half-open byte ranges, without struct padding or version tag.

   | Range | Contents |
   | --- | --- |
   | 0..4160 | Four 1040-byte roots in workspace, metadata owner, source, toolchain order, each ID then exact UTF-8 path zero-filled to 1024 |
   | 4160..4256 | Build then bundle pin, each raw generation[16] and digest[32] |
   | 4256..4814 | Original 558-byte sealed file including checksum |
   | 4814..5255 | Nine ID and stamp pairs in creation order, app root then eight layout entries, equal to seal bytes [85,526) and observed app pins |
   | 5255..7482 | Seventeen 131-byte nodes, build box, stage box, build record, bundle record, evidence, App/CLI/Storage build images, app root then eight layout entries |

   ID is zero-extended Darwin u32 device in u64 then u64 inode. Encode
   each node from oracle `stats` in wire order, ID, full u16 mode, u32
   uid and gid, i64 size, u64 links, modified, changed, born, u32 flags
   and generation, then `stamp` (u8 tag and 32 bytes). Each time is two
   signed i64 words, seconds and nanoseconds in [0,10^9) for the latter.
   Use integer divmod on mtime_ns and ctime_ns and native birth.parts()
   as preserved in the stable tuple. Require the oracle's ABI, named/held
   and Python/native agreement. No float birth, atime, rounding or
   substitute zero. Preserve negative seconds and zero generation.
   Check ranges before conversion, all tails, uniqueness, modes, links,
   stamps and sizes. Keep raw provenance and payload comparisons separate.
3. On clean admission the worker decodes the launcher value with
   `local.baseline_decode(bytes, roots, build_pin, bundle_pin)` using the
   separate kind-1 fields. Keep that immutable decoded value in the
   fixed session. Independently repeat the passive observations as in
   [source_fixture_inspect_baseline](../../odin/desktopimage/native/source_read_darwin_test.odin).
   Open workspace then store, bind once, call
   `local.inspect_build_baseline(&ws, build_pin, allocator)` then
   `local.inspect_release_baseline(&ws, roots, &build, bundle_pin, allocator)`
   with `local.Release_Baseline_Roots{workspace, metadata_owner, source, toolchain}`.
   Require Allow/Unchanged/None/None for each, then
   `local.baseline_equal(&baseline, &observed)`. Encode both separately
   with `local.baseline_encode` into exact `local.RELEASE_BASELINE_SIZE`
   buffers. Require (7482, None) and byte equality to the original.
   This second inventory checks the launcher's earlier cuts. Never
   promote it to the original. Call inspect_staged independently, check
   both closes in order even on partial failure and compare with Python
   before projection. No grant, current, consume, read_release_source,
   scratch or tool on failed admission. No nested work lock.
4. Preserve decoder priority, wrong size Bounds, invalid supplied roots
   Identity, wire failure Record, differing pins Pin, differing root
   witnesses Identity, invalid remaining witness Record. A structurally
   valid different stat may decode and round-trip. Require the independent
   inventory comparison to reject it before projection. Record comparison
   failures as fixture failures separate from native errors. Probe each
   field, truncation, excess, swapped origins, zero tails, signed time and
   nanosecond limits, birth-only and generation-only drift, resealed
   mismatches and omitted comparison mutants. Retain the
   [passive inventory controls](../../odin/desktopdelivery/local/release_baseline_darwin_test.odin)
   including short output and untouched excess capacity.

## Fixture transport and binding

Use a fresh connected local stream pair. Spawn with file actions as in
OfflineRun._spawn, duplicating sources with CLOEXEC above all destinations
first. Map private null stdin and bounded separately drained test logs to
0..2, workspace to 3, locked release parent to 4, test socket to 5 and
run owner to 6. Close unrelated copies, set CLOEXEC immediately in the
child, never unlock shared descriptions. Parent retains original descriptors,
including source and tools. No arbitrary inherited FD proves authority.

Use one foreground worker per case. Duplicate every source with
F_DUPFD_CLOEXEC at minimum 20 before POSIX_SPAWN_DUP2. Keep all other
handles non-inheritable, including the Python endpoint and inventory.
Close temporary duplicates and the child endpoint in Python immediately
after spawn. Pass no install or build FDs 7/8. Require the selected test
itself to receive 3..6, mark them CLOEXEC, verify directory identities,
canonical paths, modes and connected stream type and complete the bound
handshake. Use the same process for the test body and mapped descriptors.
Do not assume a runner forwards FDs across another exec. Missing, swapped,
closed or extra inherited handles, a second worker or absent handshake
fail closed. Never recover by reopening supplied paths. The worker owns
each inherited copy once, distinct from workspace_open duplicates.
Keep 5 through the final reply, then close and require EOF on both ends
using half-close, drained logs and the direct child's final wait.

Use a test-only outer framing distinct from approval traffic.
`NOKOCPT1 | u32be payload_length | u32be sequence | u8 kind | body`
with length including sequence and kind, 5..1048576, one synchronous
request and matching response at a time, monotonically increasing from 1,
at most 65536 pairs including data, no wrap. Fix kinds in order from 1
for inspect inputs, inspected rows, projected inputs, consume, current,
observation, bytes, containment and final result. Child initiates each
exchange. The first request is empty. Its reply fixes the case, attempt,
roots and pins before inspection. After the common binding send five
ID plus u32-length path pairs (four in baseline order then parent),
build and bundle pins, tree[32], then exactly 7482 baseline bytes.
For case 1 the first kind-2 request carries exactly the independently
encoded native inventory after binding, the second the actual
`decode_inspected` body. Distinguish by frozen position, require empty
bound acknowledgements after exact comparison and deep recheck. Use
this same clean prefix for subsequent admitted cases. No baseline in
kind 3, Open, argv, environment or a new descriptor. Inspection-only
negatives below omit the baseline suffix and inventory exchange by
fixed case ID and never reach a grant. The child requests projected
inputs only after agreement. Use the
[approval widths](../../docs/migration/desktop-image-approval.md)
for roots, pins, rows, G and times, fixed enum tags for cases, outcomes
and effects, length-prefixed bounded blobs for Open and words. Include
attempt (16 bytes) and case (u32be) from that first reply onward.
Require exact lengths, counts, order
and EOF, no ancillary rights. Stream bytes by observation, member index,
u64 offset and 1..262144 bytes per frame to exact declared length. No raw
payloads in logs or filesystem mailboxes. Bound total bytes by the three
observations and role caps. Use full chunks except each last chunk.
At the caps this takes 3 × (1 + 64 + 3 × 2048) = 18627 data pairs,
leaving 46909 for control including every current and final result.
Count both budgets before each exchange. Never coalesce current samples.
Use u32be blob lengths, cap R/Policy/Open at 524288/262144/1048576.
Split projected input across repeated kind-3 exchanges with u32be total
and contiguous offset, at most 262144 bytes per part. Encode exactly
one framed Open, two raw digests and seven framed words (canonical
lengths 7,7,97,8,97,9,64), hence at most 1048961 bytes for that
canonical body. Exercise oversize inputs separately at the owning decoder
when outer limits would intervene. Stream event evidence in order with
the exchanges, leaving only bounded counters and outcomes for the final
reply. Handle EINTR and short IO, suppress SIGPIPE,
poll with finite deadlines and drain logs concurrently. Timeout, disconnect,
extra data, missing final response, cleanup error or abnormal wait fails
the case. Stop, contain and reap the owned child before releasing custody.
No retry or resumption.

Python supplies separately retained roots and pins first. After inspected
rows agree, Python builds the canonical R and Produce Open from the
published version 1 layouts with independent test Policy bytes and pin.
Supply the external R and Policy hashes and seven literal command words
separately from Open. Keep test traffic confined to the fixture, never
accepted as a real owner exchange. Use the exact inner Release discriminator
required by approval_request_fields and G, not Fixture, with fresh nonzero
caller/run (run.caller/run.run), attempt, nonce, channel and child IDs.
Set Produce network mask 0x1f in both records solely as syntax, zero review,
manifest and destination, no prior records. No network capability exists.
Use inert Developer_ID_Plan references, explicit domains=none, matching team,
bundle ID, policy fields and fixed tool spellings per the approval design.
Never resolve them. Pin the synthetic policy independently of Open.
Use finite raw monotonic deadlines with G <= R. No production trust,
peer authentication, durable burn or approval is inferred.

Use check.expected_vectors on canonical strings, raw generation and version
bytes. Require App/CLI/Storage counts 15/16/15, every flag including both
linker flags, literal spaces, historical `.build-<generation>` output,
CLI-only final version define and darwin_arm64 on build wire and target
flag. R uses darwin-arm64, emaki/hako-sqlite/http-tls/soko in order,
raw 40-byte lowercase revisions, original build and bundle pins and
independently measured Darwin tree. Keep R member widths U/U/W distinct
from the tree's N/N/N. Hash complete R and Policy including magic. Require
`produce --build PIN --bundle PIN --request HEX` via di.parse_image_command
and di.decide_image_command returning Read_Authority. Compare Open.argv to
SHA-256 of each of these seven words followed by NUL in sequence. These
are data supplied to the parser, distinct from runner argv.

Decode with `n.approval_decode(n.Approval_Open, bytes)`, compare complete
grant, IDs and bindings to the fixture owner and require
`n.approval_project(&open, request_pin, policy_pin, &inspected, command, decision) -> (n.Approval_Projection, dd.Error)`.
Then `n.approval_source_expected(&p) -> (local.Release_Source_Expected, dd.Error)`.
Require None throughout. Build n.Engine_Input with p.grant, &p.authority,
&inspected, &expected, &p.policy, p.signing_text, paths, p.asset and tracked
allocator. Under the canonical parent derive candidate-<attempt>/SOURCE,
its Noko.app, sibling noko-app-<version>-darwin-arm64.dmg and
work-<nonce>/{archive.zip,empty.plist,mount} for source, app, dmg, zip,
entitlements and mountpoint respectively. IDs are 32 lowercase hex.
Create none in the harness. Check every derived operand including future
suffixes against tool, inventory and NUL limits before effects.

## One native call path, two tests

Use one fixed-address session per attempt. In n's types the adapter calls

```odin
source_walk_open(o: ^Source_Walk_Owner, workspace, store, parent: posix.FD,
                 projection: ^Approval_Projection, baseline: ^local.Release_Baseline,
                 input: ^Engine_Input, data: rawptr,
                 current: proc(rawptr, Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome),
                 containment: proc(rawptr, Engine_Boundary) -> Engine_Outcome) -> Engine_Outcome
source_walk_read_source(data: rawptr, b: Engine_Boundary, expected: ^local.Release_Source_Expected) -> (^local.Release_Source, Engine_Outcome)
source_walk_copy_source(data: rawptr, b: Engine_Boundary, s: ^local.Release_Source) -> Engine_Outcome
source_walk_stage_copy(data: rawptr, b: Engine_Boundary) -> (Engine_Stage_Copy, Engine_Outcome)
source_walk_contain(o: ^Source_Walk_Owner) -> Engine_Outcome
source_walk_close(o: ^Source_Walk_Owner) -> Engine_Outcome
```

Open with 3,6,4, &projection, &baseline, &input, session data and
both callbacks, as in [walk_fixture_open](../../odin/desktopimage/native/source_walk_darwin_test.odin).
Borrow the original decoded baseline unchanged through close. Compare
projected roots, pins and tree to the independently supplied fields.
Preserve walk argument, engine, path and parent guards, then read-open
argument, request, input, authority and expected-pin guards. With these
valid, probe nil baseline (Authority) and empty nonnil (Identity) only
at open, both Refused with no cleanup error or consumption. Record
open and close separately even when close repeats a latched failure.
Self-equality checks validity only.

For each of Build_Argv, Source_Recheck and the private final locked
reread, require entry live, the three successful delivery lease samples
(entry, before revalidation, inside revalidation), post-read live,
then native `local.baseline_matches` before stage checks, comparison
with first where applicable and final live before publication or success.
A latched current failure wins, retaining delivery cleanup. Otherwise
propagate nonclean delivery first, then post-read veto, then baseline
mismatch (Refused/Identity/None, destroyed temporary, nil source or
empty walk, no final live). Recovery or cleanup uncertainty yields
Unknown, IO or Allocation alone Failed. Preserve earlier snapshots,
first primary, first cleanup and fence repeated calls without new
samples. Keep the exact second-pointer gate before copy and again
before the final read. Compare each public success independently with
baseline_matches and the oracle. The private temporary never escapes.

For the three callbacks forward the
session's **owner address** as data, preserving the original boundary,
expected pointer and returned source pointer. Record actual calls and
results. Consume the exact test grant once. At each current check compare
the consumed grant and step, owner-held leases, named roots and retained
originals, cancellation and positive nondecreasing CLOCK_MONOTONIC_RAW
samples with local-before <= owner <= local-after < G <= R. Use
offline_launcher.clock_ns() on the Python side. Refuse stale, missing or
late replies. Keep containment permission independent for the original
Private_Copy boundary. No recursive reader or new lock inside current.
These are unconditional requirements for every accepted prefix and real
journey. The synthetic rejection probes below separate the actual owner
observation from the deliberately faulty test input to a single consumer.

* Direct case follows the cut 3 prepared test. After consume, call read
  at Build_Argv and Source_Recheck with the same expected pointer and
  current checks, then copy at Private_Copy with only the second pointer,
  current, walk at Private_Copy, current and observe while still held.
  Require distinct immutable snapshots, local.release_source_same_continuity,
  fresh walk buffers disjoint from both sources, nil directory slots and
  observed app root. Contain explicitly before close.
* Engine case calls `n.engine_produce(&input, &effects) -> n.Engine_Result`.
  Use n.Engine_Effects.data = session, consume, current, three forwarding
  callbacks, a counted test-only keychain observation matching the inert
  signing binding at Explicit_Keychain and cleanup. Populate preflight,
  execute, measure, walk_app, signature, write_record, read_set and
  close_candidate with typed counting traps returning empty outputs and
  Refused/Invalid/None. Trap any other later callback too. No nil required
  slots. Compare consecutive distinct current steps to Produce_Grant,
  Build_Argv, Darwin_Stage, Creation_Pins, Source_Custody, Explicit_Keychain,
  Source_Recheck, Private_Copy, Sign_Storage. Preserve repeated samples and
  check callback order within each step. At entry to Sign_Storage, after
  the independent observation, return Refused/Cancelled/None from current
  before preflight. Require that outcome, row.s.progress.last Private_Copy,
  consumed 1, one consume, one keychain, two reads, one copy and walk,
  one cleanup, zero trap calls and empty production, submission, verification,
  move and receipt evidence. Cleanup checks the actual stopping boundary,
  zero set and attachment and calls source_walk_contain even with no set.
  Respect engine_stop's early unconsumed and Recovery cases on negatives.

Do the synchronous oracle comparison inside the forwarding callbacks before
returning their successful results. A failed comparison fails the test and
stops forward work. Keep Open storage, projection (argv slices borrow it),
paths, input, session, allocator and test host alive and stable through
engine return and close. No escaping temporary strings. Borrow both source
pointers and walk slices, never free them separately. source_walk_close
releases owner resources without removing scratch. Check it on every path,
then release inspection storage, buffers and inherited handles exactly once.
Check allocation, growth, casts, writes and closes before reporting success.
Keep first primary and cleanup separately. Unknown creation or lost custody
leaves unprovable names fenced. Never recursively delete a suspect tree,
adopt a replacement or repair an input.

## Independent observation

Use `check.observe_source(workspace, metadata_owner, build_pin, bundle_pin, inspected_tree, reviewed) -> check.StageRecord`
before admission and after child cleanup, and again after a simulated
review delay under the same lease without extending G. Roots are
`check.Root(str, (device, inode))`, pins `check.Pin(bytes, bytes)`, tree
raw digest. Record strings and digests in ReviewedExport use bytes.
Require identical observations or the precise check-mode rejection above.
On interrupted or refused work still check preservation where possible.
This API closes its descriptors and returns neither bytes nor identity
history. Use the existing private_copy_oracle.py operations.

1. `hold_source(workspace: check.Root, metadata_owner: check.Root, build_pin: check.Pin, bundle_pin: check.Pin, inspected_tree: bytes, reviewed: check.ReviewedExport, *, canonical_icon, ticket=None, build_mode=2) -> ContextManager[Baseline]` retains descriptors,
   stable stats excluding atime, exact names, raw metadata and sealed
   bytes from publication. Supply exact reviewed icon bytes and the
   applicable forbidden host/name pair. Use build_mode=1 only for Check.
   Require Baseline.recheck() at every sample and deep=True around
   inspection, admission, cleanup and delayed reread. Its first failure
   stays latched. Never clear it to collect later observations.
   Reopen every absolute route component from /
   without following links. Match byte-exact enumerated spellings, Darwin
   F_GETPATH and independently pinned paths, including spaces. Reject
   normalization, case or symlink aliases, controls, dot components, empty
   segments, invalid UTF-8, NUL, components over 255 and paths over 1023
   bytes. Check named/held pairs, ancestry, device, nonzero inode, euid,
   private modes, ACLs, flags, disjoint roots except run/workspace on one
   device. Use fresh directory positions. Do not freeze parent timestamps
   across expected scratch creation/removal. Check original nodes against
   the first baseline at every boundary, never roll it forward.
2. Use offline_reader_files.open_node(private=True), names and bounded
   reads with exact EOF. Inspect both 0700 boxes, exact build leaves and
   bundle contents, 0600 records, 0755 images and named 0400
   stage-metadata-<bundle-generation> in run. Use check.read_build_record,
   read_stage_record, read_creation and tree_digest on actual bytes and
   rows. Check raw pin hashes, generations, all build fields and vectors,
   build-to-stage role bytes, bundle build link and inspected tree. Match
   sealed magic, size, checksum, workspace and full bundle pin and all
   nine ordered device/inode/stamp tuples. Preserve evidence inode and
   bytes even for a valid same-byte replacement.
3. Define Walk as the returned root ID pair, tuple of eight check.Member
   values and a single-use iterator of indexed byte chunks. For each
   source response send its actual pins, revision, target, description,
   nil bitmap and chunks. Compare each directly to the same pinned stage
   baseline before acknowledging. For the walk send its actual root,
   rows, nil bitmap and chunks. No hashes in place of data.
   Use hold_parent(baseline, parent_root, sentinels) under the separate
   lock. Decode views 1 and 2 by decode_source_header and compare_source,
   view 3 by decode_walk_header, all with nil bitmap 0x45 and decode_chunk
   for indices 1,3,4,5,7 in order. Use observed_member for actual counts.
   Save first = observe_copy(baseline, parent, attempt) after copy.
   `compare_copy(baseline, parent, attempt, observed, first=first, observed_member=record)`
   opens the independently derived candidate while the driver waits,
   again after walk. Require check_contained after successful containment.
   Require 0700 candidate containing only SOURCE,
   0700 SOURCE containing only Noko.app. Enumerate the exact unsigned
   [nine-node table](../../docs/migration/desktop-image-copy.md#create-under-the-release-parent)
   from a literal oracle inventory including root, with exact kind, mode
   and role. No signature or ticket slots. Require distinct identities
   across all originals and scratch, scratch on parent device, regular
   files single-link. Match actual walk root, eight ordered members,
   file lengths, SHA-256 and bytes to both reads and both disks. Compare
   contiguous chunks directly with retained source and fresh copy reads.
   Reopen from parent independently, repeat listings and named/held checks
   after the last byte. Require unchanged scratch identities and stats
   across observations and exact sentinel-only baseline after containment.
   Reopen demonstrates visibility. Sync ordering and failures need their
   own controls, and these observations cannot prove crash durability.
4. Reparse both sides with check.inspect_plist (exact reviewed template,
   numeric core, number and duplicate-free dictionary), inspect_icon
   (also require exact independently supplied synthetic bytes and verify
   PNG chunks, CRCs and bounded decompression for that fixture) and
   inspect_macho on every executable. Keep full command bounds, alignment,
   exact consumption, arm64 subtype, executable, macOS version/tool array,
   signature range, unique dyld, all library paths and closed allowlist.
   Preserve 256 KiB record/plist, 16 MiB icon and 512 MiB per executable.
5. Apply the [metadata contract](../../docs/migration/desktop-image-metadata.md)
   to both trees. Supplement DarwinMetadata's ordinary view in the new
   module with bounded compression-visible flistxattr, exact set equality,
   raw fgetxattr probes including unlisted absence and forbidden ticket
   host, and repeated ACL and value checks. Require ENOATTR or stable
   1..4096-byte provenance, tag 1/zero or 2/nonzero digest respectively.
   Never copy, set or strip provenance. Scratch stamps may differ from
   source. Record genuine absence and OS-stamped cases separately.
   Python cannot infer empty-creation pins from final metadata. Require
   owner capture tests and fault evidence separately. Missing Darwin stat
   precision, metadata access or a real variant leaves that coverage open.

## Disposable inputs

Keep disposable synthetic Darwin inputs separate from real builds. Use
the independent construction precedent in test_offline_source_readers.py
(host creation before writes, role-distinct Mach-O fixtures, template,
synthetic icon, full records and resealed creation evidence), exclusive
run lock and fresh locked parent. Never substitute SyntheticMetadata for
actual Darwin observations. Build the following locally without delivery.

* In a new private base with spaces create sibling run owner, source
  export, toolchain export and release parent, with literal workspace
  under run owner. Use that fixture's SOURCE_FILES and TOOL_FILES bytes,
  modes and independent snapshot and component encodings. Construct
  ReviewedExport from those expectations, held root IDs, REVISION, SOKO,
  version `2.4.7-rc.3+offline`, floor 90, number 93, darwin-arm64,
  SHA-256 of icon() and the repository template. Run inspect_export.
  Generate fresh nonzero caller/run IDs in place of OfflineRun's IDs.
* Use its 16-byte BUILD_ID and STAGE_ID in isolated roots, LEAVES order,
  fixture_vectors and Release mode 2. Use macho(1), macho(2), macho(3)
  for app, CLI and storage respectively. For partial-write cases extend
  the CLI to exactly 262145 bytes by inserting zero fill before its final
  16 marker bytes and setting LC_CODE_SIGNATURE.dataoff to 262129
  little endian. Require the same loader validation. This spans three
  128 KiB writes with full progress and two transport chunks. Use the
  template rendered with 2.4.7 and 93 and the ten PNG representations
  from icon(), measuring exact lengths and hashes before any writes.
* Encode build_wire, fixture_tree and stage_wire independently in the
  Darwin format. For a path of p bytes each record/tree row costs
  4+p+12+8+32 bytes, each R row 4+p+4+8+32. Bind three build rows,
  eight STAGE_ROWS and nine creation slots. Seal exactly 558 bytes
  (21 magic, 16 workspace, 48 bundle pin, 9 × 49, 32 checksum).
  Retain the actual empty creation observations through finalization.
  Use the same FD map, isolation, independent checks, inspected rows,
  projection and owner lifetime as for real Release. Synthetic success
  gives no real fixture credit.

## Fault sites and attribution

Keep Python-only malformed transcript and filesystem tests separate.
For each negative freeze an independently expected clean prefix and
first rejecting call, including nested current ordinals within that call,
before injection. Use a matching clean control on fresh inputs. Record
entry, actual injection and observed delta, owner verdict, tuple delivered
to the caller, raw return before adapter normalization, engine projection
and cleanup separately. Require exactly one scheduled injection (each
named site once for paired failures). An absent site, earlier refusal,
unexpected success, extra call or different first failure fails the test.
If a guard accepts bad input, latch failure immediately on return or at
the first unexpected callback, block further forward work and contain.
No later refusal can rescue it. Keep traps and the signing stop armed.
Require a discriminating skip mutant for internal attribution. When public
observations cannot distinguish sites, leave that guard open for an owner
test. Never infer a private branch from an error code alone.

1. **Admission.** For already malformed stage, tree, role, mode, plist,
   icon, loader, wire format or creation slots, first retain a valid
   independent baseline. Inject before child inspection and recompute
   dependent record hashes, supplied inspection pin and seal only as
   required to isolate the fault. Record the independent rejection as a
   separate observation. Send only the inspection inputs to the real
   inspect_staged call and require its predicted refusal, empty bundle,
   closes and terminal report without projected inputs. An unexpected
   Allow terminates the probe. Credit inspection alone. Never synthesize
   an inspected bundle. For parser, decode and projection probes first
   pass unchanged inspection and row agreement, then vary only the named
   input at the target call (e.g. external request pin at approval_project
   gives Pin). Preserve the valid control values separately. Do not
   pre-reject the planted difference in a duplicate adapter comparison.
2. **After admission.** For native reads require the complete clean
   independent preflight, inspection, R, Open, projection and owner open
   first. Keep the initial pins, expectations, held descriptors, bytes
   and stats frozen. Pause synchronously immediately before Build_Argv
   read for pre-read drift (including each zero or stale creation row
   with repaired checksum), after acknowledged first read before the
   second, inside copy at the scheduled current with observed partial
   CLI length, or after verified copy before walk. Never rerun admission
   as a gate on the changed tree. Attribute a pin failure to the first
   reader that sees it. The frozen launcher baseline
   now witnesses even a same-byte replacement before the first read.
3. **Original custody.** Run paired host and native cases. In the host
   case current refuses on the first detected drift, including after
   successful walk before the next boundary. No native final-read credit
   after walk. In the native case retain and report the failed independent
   comparison at every sample. Only for the declared synthetic delta
   from its ordinal through the target return, separate that observation
   from the test current reply. Require the exact changed names, old and
   new node observations and prescribed link/stat consequences, including
   affected parent times. Keep every unrelated comparison, original root
   binding, both locks, consumed grant, cancellation and real clock checks
   active. Any other difference aborts. Never refresh the baseline or
   authorize a replacement. Compare intervening scratch to the frozen
   source, recording live drift separately. Require Complete current
   replies throughout this interval and no adapter veto.

   In particular replace only the named 0400 evidence with a fresh inode
   holding identical valid bytes. Separately replace a staged node with
   identical bytes and valid fresh creation evidence. Also vary only
   build CLI mtime with unchanged content and record all consequent
   stat changes. Cross all three drifts with all three locked reads.
   Before first read require Build_Argv nil/Refused/Identity/None,
   no keychain, second read or scratch. Between reads require
   Source_Recheck nil/Refused/Identity/None with no copy. During copy or
   before walk require successful copy, independent disk agreement, walk
   sampling through the final locked reread, empty walk and
   Refused/Identity/None from source_walk_stage_copy at source_read_final.
   Pair with controls removing the respective baseline and continuity
   comparisons separately. Later first-versus-next checks can mask a
   deletion. Require a distinguishing prefix or owner-level witness
   before credit. Keep earlier delivery failures distinct from valid
   changed inventories.
   Restore strict reporting at target return. On cleanup and delayed
   reread require the planted difference alone, intact held bytes for
   replacements and all unaffected originals unchanged. Such cases can
   only demonstrate rejection. Real and clean cases require full equality.
4. **Current.** Separate adapter tests for missing, stale, out-of-bracket
   or late replies from native tests. For the latter first require the
   genuine owner response and local bracket to pass. At exactly one
   test callback return substitute a copy of the tuple with Complete/None/None
   and one bad field. Leave the boundary and stored grant untouched.
   Distinguish engine effects.current outside forwarding from the owner
   callback nested inside read or walk. Target engine_current, source_read_live
   and source_walk_custody separately (first walk slot for custody).
   Require the respective caller to refuse before its next forward sample
   or effect. Use one unequal grant field, zero time or previous accepted
   time minus one (previous > 1 in that caller's clock history) for
   Authority. Use now == G < R and now == G == R for Timeout, where
   G and R denote deadlines. Equal deadlines exercise a shared boundary,
   with no independent kill claim for a shadowed R comparison. G == R + 1
   with checked arithmetic belongs at Open decode via approval_request_grant
   before projection or current. Never relax G <= R to isolate a branch.

5. **Returned data.** For engine member mismatch, first complete the
   genuine walk and synchronous oracle comparison. Change one field of
   the by-value result at the forwarding return only. Keep owned bytes
   immutable. Require engine rejection before Sign_Storage. For scratch
   drift pause after the clean disk observation before walk, then require
   the native walk rejection before any successful walk observation.

These substitutions exist only in private test code for fixed
synthetic rejection rows. No caller-supplied override, altered production
guard, real authority, general fault switch or accepted result is possible.
Test each bound and one beyond, including framing and metadata.

* Change each root, descriptor, lease, grant field, policy, target spelling,
  dependency/order/count, argv word, output parent, role, mode, tree,
  template, icon, loader and evidence field. Try portable formats, all
  nine zero/stale pins and same-byte replacement with valid rewritten
  evidence between reads, during copy and after walk. Distinguish host
  detection after walk from the native final locked read. Exercise clock
  rollback, both deadline equalities, cancellation at every boundary,
  missing/substituted callbacks, stale first pointer and repeated walk.
* Change each scratch node, same-inode bytes or stat, membership and
  canonical spelling. Include alias, hard link, symlink, FIFO, ACL,
  extra fork, hidden xattr, early seal, both ticket forms, collisions and
  foreign sentinels. Assert no earlier scratch, no later effects, no
  partial output, exact verified subset removed or remaining fenced.
  Require real denial, mid-copy cancellation at a current sample with
  observed partial creation, next-boundary stop and delayed preservation.
* Predeclare exact outcomes by injection site. Examples include stale
  pointer Authority, same-byte replaced evidence Identity at final read,
  walk mode drift Metadata, returned member mismatch Stale in engine,
  allocator failure Failed/Allocation and denied containment Unknown.
  Preserve Busy, Timeout, Cancelled, Bounds, Membership, Pin, IO and
  independent cleanup precedence. Compare row, primary, cleanup, remaining
  names and handle counts even on paired failures. Sweep failing allocator
  indices. Require owner-level independent controls for each create,
  post-create inspection, short IO, zero progress, EINTR, sync, reopen,
  enumeration, close and cleanup alone and paired, plus one killed mutant
  per guard. External callbacks cannot inject every internal syscall or
  see every private pin. Uncovered sites remain gaps pending separately
  reviewed test-only controls. No production switches or host interposition.

## CaseEvidence

Both entry points return a JSON object after close and reap. Use this
closed schema, with every key required. Brackets mean ordered arrays,
? permits JSON null only for a fact unavailable or inapplicable at the
recorded prefix. S is a string, B a boolean, N a nonnegative integer,
I a signed integer, H lowercase 64-hex SHA-256, U a canonical unsigned
decimal u64 string. Use exact enum names, including None for no error.

```text
CaseEvidence = {
  schema:1, id:S, mode:"synthetic"|"check"|"release", path:"empty"|"decoy",
  route:"direct"|"engine", attempt:S, verdict:"matched"|"failed"|"open",
  reason:S, expected:Trace, actual:Trace, faults:[Fault], samples:[Sample],
  members:[Member], nodes:[Node], commands:[Command], decoyStarts:N,
  handlesBefore:N?, handlesAfter:N?, leakedBytes:U?, badMemory:B?,
  locksHeld:B, isolated:B, delayedComparison:S, mutants:[Mutant]
}
Trace = {prefix:[Event], guard:S?, stop:S?, last:S?, consumed:N,
         outcome:Outcome?, containment:Outcome?, close:Outcome?,
         traps:N, laterEvidenceEmpty:B?, remaining:[S], fenced:[S]}
Event = {call:S, phase:S, step:S?, ordinal:N, result:Outcome?}
Outcome = {status:S, primary:S, cleanup:S}
Fault = {owner:S, call:S, step:S?, ordinal:N, subject:S, planned:S,
         observed:S?, hits:N}
Sample = {event:N, owner:S, custody:S, before:U?, now:U?, after:U?,
          grant:H?, grantDeadline:U, requestDeadline:U, ownerResult:Outcome,
          deliveredGrant:H?, deliveredNow:U?, deliveredResult:Outcome?}
Member = {view:S, index:N, name:S, length:U, digest:H, bytesEqual:B}
Node = {view:S, name:S, device:U, inode:U, stampTag:N?, stampHash:H?,
        identityEqual:B?, stampEqual:B?, statEqual:B?, distinct:B?}
Command = {argv:[S], exit:I?, stdout:S, stderr:S, complete:B}
Mutant = {guard:S, revision:S, result:"killed"|"survived"|"open", log:S?}
```

Keep the schema closed. Use ordered Event.call values for inventory,
decode, equal, both encodes, byte comparisons, staged inspection and
each locked comparison observable at the public boundary. Include
the origin and sampling cut in Node.view and exact changed fields in
Fault.observed. Preserve full operands privately for comparison, never
infer an internal call from a matching outcome.

Attempt is 32 lowercase hex. Generate it before setup. Record ordered
entry/return events including repeated samples, cleanup and traps.
Sample.event is the zero-based current entry index in actual.prefix.
Hash canonical grant encodings. Preserve separate observed and delivered
times. Use the actual decision/status for each API and retain primary
and cleanup separately. Compare the complete engine row in process.
Emit five Member rows per complete byte view keyed by zero-based stage
index, including baseline, both reads, both scratch observations, walk
and original rereads. Record actual measured counts and hashes on partial
views, never fill missing rows from expectations. Node rows cover held
and named identities at each comparison, including roots and evidence.
Compare to the first baseline of that tree and record cross-tree
distinctness separately. Keep missing names in the observed fault delta.

Record each foreground command with absolute complete stdout and stderr
paths, even for empty streams, and final exit (negative signal on abnormal
wait). Bound private driver logs at 16 MiB per stream, drain overflow
while containing and mark incomplete. Preserve delivery's tighter caps.
Persist partial evidence on failure. Discovery asserts matched, and the
coordinator serializes each result with its revision and environment
evidence. A matched negative requires its exact refusal and all applicable
observations. Null required evidence, truncated logs or missing prerequisites
cannot match. A case match alone never closes the mutation or real gates.

Coordinator evidence per exact revision includes reviewed input and tool
pins, OS/arch, mode, isolation and lease observations, separate case IDs,
expected and actual prefixes, byte counts and digests by member, identity
and stamp comparisons, stop/cleanup and leak results, mutant and fault
coverage, zero decoy starts, command, final exit and complete stdout/stderr
log paths for every check. Keep private binary and trace paths under
.raven, redact sensitive data and never log raw frames. Preserve the two
heavy-slot budget, search limits and intact evidence keys. Missing logs,
timeouts, unavailable fixtures or unreviewed revisions stay open.

Retain type/vet, package and importer checks, fatal bad memory, safety,
sanitizers, modes, existing reader tests, dry, preflight, compiler identity,
A/B and child custody journeys, independent review and final integration.
Keep pre-state equivalence, 62 effects, 107 directed and 1,000 seeded
traces, exhaustive safe, six refutations and separate current Odin replay.
This synchronous fixture observes existing calls and compares existing
encodings. No new state machine or exact algorithm is proposed. Before
adding arbitration, distributed authority or recovery require separate
invariant review, Quint simulation, exhaustive checking, negative witnesses
and replay. A new exact algorithm needs a reviewed Lean theorem and proof
before code. No implementation, checks, host trust, approval or release
evidence is supplied by this design.
