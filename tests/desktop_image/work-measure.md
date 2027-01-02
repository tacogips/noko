# First native W measurement on Darwin arm64

Design only. Source reviewed at `30c406c3b0d854ddb940e3bdc22a130b7c1c3831`.
Keep the separately pinned W revision, Raven revision, evidence keys, bounds
and both corpora in [inventory](work_replay/inventory_darwin.odin).
Apply [work replay](work-replay.md#2-first-native-measurement-before-q),
[the direct consumer](private-copy-consumer.md) and
[case 1](private-copy-case-wire.md) without extending the case 1 wire.

**Invariant.** A change in the physical parent P supplies no authorized
prefix. Only a delivered post can append one. Compare two independently
observed facts with the retained experiment, the appearance of the empty
candidate and subsequent cancellation at signing entry. Keep every gap
visible. Neither observation establishes a single complete W transition.

## Separate the inputs from execution

Start inside `tests/desktop_image/work_replay`, package main, Darwin test
files only. Keep inventory main, its descriptor ownership, candidate and
replay rejection (`Field_Fixture_Inventory`, 3), old tests and all gates
unchanged. No production exports, private access, wrapper around a native
test, new exchange, Python peer during execution, command integration or
Q actor. The new standalone test entry is selected explicitly in an
isolated process per case. Ordinary unit tests exercise the components on
private inputs. Keep the integration entry in a separately enabled test
build so a missing fixture in an enabled run fails. Never dispatch on an
arbitrary directory, trace name or request supplied by the environment.

Freeze an independent reviewed table in `measure_plan_darwin_test.odin`
binding the exact evidence key, corpus, manifest digest, ordinal, basename,
row count, field coverage below, fixture revision and seed pins, case,
perturbation and ordered callback plan. Missing review, pins, supported
host, originals or field inventory blocks that dispatch. A partial table
can enable only this test experiment. It cannot enable candidate or replay.
Keep seeded inventory a separate mandatory gate. No selected seeded case.

* For the directed measurement use inherited read-only manifest and corpus
  parents 3 and 4, exact validated leaf names and the external directed
  digest as for inventory. Require the **whole** directed gate including
  all 1,062 entries, 16,469 rows, 5,880,113 trace bytes, exact directory,
  digests, metadata, links and checked closes before opening the fixture.
  Preserve caller ownership by giving `inventory_command` checked duplicates
  and its usual five arguments. It consumes both and returns no rows.
  Bind both original leaf spellings in the reviewed test plan.
  Prevalidate with inventory_request before transfer,
  since an argument rejection leaves both descriptors with the caller.
* In the separate selector repeat the pinned manifest read and
  `inventory_decode` with the full directed list. Select entry **292**
  (line 293), exactly `iwc_produce_0_appended_cancel_0293_run.itf.json`,
  12 rows. Use the existing held directory/file checks and byte limits
  again on reuse, including name, identity, size, exact read, EOF, digest,
  stability and closes. Call `validate_trace` on those same bytes. Its
  framing helpers are file-private and it discards rows. First implement
  a test-local bounded extraction of the already validated root's states
  array (decoded keys, JSON string/escape and depth aware, original spans,
  no reserialization). Call `decode_work` at 0..11 and
  `check_work_audit_link` again. Require exactly twelve and complete
  consumption. Recheck full inventory across selection and after the run,
  closing original parents once. Publish only owned typed rows after all
  selection checks. No abbreviated ITF, relaxed parser or changes to the
  validator. Negative fixture tests get separate IDs, never substitute
  their events for a missing directed run.

The following is the **expected side only**, from
[cleanPrefix and the directed declaration](../../specs/desktopimagework.qnt).
Check the selected original against it. Audit is the preceding state,
initially zero. Operation is 0 initially, 1 thereafter. State columns are
prefix, phase and stopped. All indices are zero-based here.

| index | input/sample | state | reply/change | coverage |
|---|---|---|---|---|
|0|init/0|0 0 false|0/0|wire only|
|1|bind/0|0 0 false|1/1|fixture Produce only, no registration|
|2|pre/0|0 1 false|1/2|open|
|3|start/0|0 2 false|1/4|open|
|4|physical/1|0 4 false|1/6|compare new namespace image only|
|5|observe/0|0 6 false|1/8|no presented W delta|
|6|sync/0|0 7 false|1/9|open|
|7|post/0|1 0 false|1/10|open|
|8|stop/1|1 0 true|5/0|compare cancellation stimulus and order only|
|9|start/0|1 0 true|2/0|unissued|
|10|inspect/0|1 0 true|6/0|unissued|
|11|foreign/0|1 0 true|2/0|unissued|

At 4 join the **actual** consumed Produce G, copy boundary 8, attempt,
P and exact leaf, first candidate creation interval (slot 0, action 1)
to the physical-new sample. At 8 join the same grant and attempt, observed
later first Sign_Storage entry (effect 9, before work creation) and
delivered cancellation to stop/cancel. Compare only when both sides exist,
with fresh independent classification of the namespace difference and
actual callback return plus engine stop. Report source event spans and
presence separately for each fact. An absent sample, earlier veto or
wrong subject is a missing or different observation. Never fill in
actual Input, Cursor, Output, audit, stopped bit, count of W writes or W
verdict from those correlations. The suffix is still mandatory on the
expected side. No W row is projected, including init.

## Standalone provisioning

Use one fresh private run under the coordinator-resolved build root, spaces
in paths, umask 077, private HOME, XDG and temporary directories, C locale,
empty PATH, no loader overrides, network denied. Reject even empty
NOKO_PACKAGING_DRY_RUN before sanitizing. Use a separate recording-decoy
PATH control with zero starts. Require an allowlisted absolute test binary,
bounded logs, finite watchdog, owned wait and exit, no other writers.
Never run compiler vectors, payloads or tools. No live keychain, account,
install, application state, credentials or network. Keep the real offline
build and release gates separate.

Provision **in process**. In addition to 0..4 inherit only 5, the held
empty private 0700 fixture directory under that run, and 6, a disjoint
read-only seed directory. Verify census, named routes and IDs before use.
No wire, response file or mailbox. A new test-only
`tests/desktop_image/work_measure_seed.py` prepares just five inert files
from [the independent seed](test_offline_source_readers.py) and
[`_payloads`](private_copy_fixture.py), with names `main.bin`, `cli.bin`,
`storage.bin`, `Info.plist`, `icon.bin`, in that order. Use macho markers
1/2/3, the reviewed template with 2.4.7 and 93, and canonical fixture
icon. Pin exact sizes and SHA-256 of each, template, export snapshots
and dependency values independently in the reviewed plan **before** use.
No pin generation from the directory under test. Check exact listing,
0600 regular single-link files, distinct identities, lengths 1..131072,
held bytes, EOF and stability. These are the only external payload inputs.
Keep generated material private. The fixture owner implements these steps
using raw descriptors and independent byte layouts.

1. Reproduce [`_prepare`](private_copy_fixture.py) with 0700 children
   `run owner`, `source export`, `toolchain export`, `release parent`
   and `run owner/workspace`. Lock store and P exclusively nonblocking
   before publication through delayed recheck. Keep originals, verify
   contention with independent descriptions outside callbacks, never
   unlock shared descriptions. P starts with only `sentinel` (0600, bytes
   `keep`). Use the literal SOURCE_FILES and TOOL_FILES under their
   respective private exports, 0755 descendant directories, 0644 files.
   Check canonical spellings, disjoint routes except workspace under store,
   device, owner and all distinct IDs. Recompute sorted snapshot preimages
   and ordered emaki/hako-sqlite/http-tls/soko digests including the Hako
   u64 length. Use the literal BUILD_ID, STAGE_ID, REVISION, SOKO,
   2.4.7-rc.3+offline, floor 90 and build 93 from the seed.
2. Construct bytes independently per `fixture_vectors`, `member_wire`,
   `_build_wire` and `_publish_stage`. Big endian, u32 blobs, mode 2,
   darwin_arm64, exact 15/16/15 words including spaces, historical
   `.build-<generation>` output and CLI define. Write `build-<hex>` with the
   three role leaves 0755 and build.record 0600. Retain first named and
   held build cut under workspace lock before stage. Publish `stage-<hex>`
   with Noko.app and the eight literal STAGE_ROWS, 0755 directories and
   executables, 0644 plist and icon, bundle.record 0600. Capture each of
   nine fresh IDs and provenance stamps immediately on exclusive creation
   before content or final modes. Use the tree and bundle v1 preimages
   with u32 kind/role/mode. Pin generations and full record hashes.
   Write `store/stage-metadata-<stage hex>` 0400, exact creation magic,
   workspace ID, bundle pin, nine stamps and trailing digest (558 bytes).
   Check writes, syncs, closes and original build preservation.
3. Under the workspace lock hold the four roots and 17 nodes in
   [`_hold_source` order](private_copy_oracle.py), verify every record,
   listing, creation and payload against the plan. Form original baseline
   bytes independently as in `_inventory` (four 1040-byte roots, two
   48-byte pins, seal, nine 49-byte witnesses, seventeen 131-byte nodes,
   exactly 7482). Retain these and the initial build cut. Release workspace
   lock before native calls. Never recursively acquire it. Compare both
   routes again before effects and immediately and at least 100 ms after
   close under custody.
4. Follow [inspect_native](private_copy/driver_darwin_test.odin) without
   exchanges. Decode original with `local.baseline_decode` and external
   roots/pins. Open workspace and store, bind stage metadata, inspect build
   then release baseline with original roots and observed build. Require
   baseline_equal and both encodings exactly equal original bytes. Require
   inspect_staged equal the complete planned bundle. Require Allow,
   Unchanged, None/None on delivery outcomes, check workspace then store
   close. Retain the inspected bundle and **original** decoded baseline.
   Never promote the inspected baseline into the expectation.
5. Only now build independent Policy, R, G and Open following
   `_policy`, `_request_tail`, `_projection` and `Projection.issue` inner
   layouts. Fresh distinct nonzero 16-byte caller, run, attempt, nonce,
   channel and child. Positive checked CLOCK_MONOTONIC_RAW nanoseconds,
   R = now + 120 s, G deadline = R minus 1 s. Inert signing text SIGNING,
   team TEST123456, fixture.identity/profile references, literal leaf,
   signer, identifiers, empty entitlement hashes, layout, keychain and
   developer paths, selector, profile, six tool pins and timeouts exactly
   per fixture. No resolution. R uses darwin-arm64, the five roots in
   workspace/store/source/tools/P order, original pins, tree, icon,
   snapshots, revisions, vectors and u8/u8/u16 member fields. Hash full
   Policy and R separately including magic. Release discriminator, Produce,
   mask 0x1f in R and G solely for syntax, zero review, manifest and
   destination. No prior issuance. Check canonical seven words
   `produce --build PIN --bundle PIN --request HEX` (7/7/97/8/97/9/64),
   digest including each NUL. Open has magic/version, channel, child,
   argv digest, G at [73,328), then framed R and Policy. Respect existing
   524288/262144/1048576 caps for R/Policy/Open.
6. Decode and compare every Open, R, Policy and grant field to those
   originals. Parse command, decide with dry-run absent, require
   Read_Authority. Call `n.approval_project(&open, request_pin, policy_pin,
   &inspected, command, decision)` and `n.approval_source_expected(&projection)`.
   Check all public fields independently, including command grant,
   manifest request and policy (Developer_ID_Application, None domains,
   Embedded), signing binding, tool arrays, parent, stage and every source
   argument, count and dependency. Compare canonical grant bytes too.
   Build n.Engine_Input only after agreement, borrowing projection authority
   and policy, inspected stage, checked expected, G, signing text, asset
   and explicit allocator. Use `candidate-<attempt>/SOURCE`, its Noko.app,
   candidate sibling of SOURCE named noko-app-2.4.7-rc.3+offline-darwin-arm64.dmg
   and `work-<nonce>/{archive.zip,empty.plist,mount}` under P. Lowercase
   32-hex IDs. Enforce all canonical, NUL, tool, inventory and suffix
   limits in derive_paths. Create none except the separate preexisting
   control. Compatibility projection grants no authority.

## First implementation seams

Use the existing aliases dd, local, di, n from the direct driver. Freeze
`measure_types_darwin_test.odin` first. The following are internal typed
signatures. All pointers are synchronous borrows, all out storage starts
empty. Split the first independent work by file, with matching unit tests.

```text
Case_ID = enum u8 { Invalid, Cancel_9, Nil_Base, Empty_Base, Cancel_8, Existing, Veto_12 }
Site = enum u8 { Invalid, Engine, Read, Copy, Walk, Contain }
Cut = enum u8 { Invalid, Initial, Before, Created, Before_Source, Copied,
                Walked, Stopping, Cleanup, Contained, Closed, Delayed }
Fault = struct { id: Case_ID, site: Site, step: di.Effect, ordinal: u16 }
Handles = struct { root, seeds: posix.FD }
Selection = struct { rows: [12]Row, digest: dd.Digest, present: bool }
Facts = struct { new_empty, cancelled: bool, physical_seen, stop_seen: bool,
                 before, after, stop: u32, grant: n.Engine_Grant }
Comparison = struct { checked, different, missing: bit_set[0..=1] }

measure_select(Inventory_Request, Inventory_Parents, mem.Allocator, ^Selection) -> Inventory_Result
measure_prepare(^Fixture, Handles, Case_ID, mem.Allocator) -> dd.Error
measure_admit(^Fixture, ^Admission, mem.Allocator) -> dd.Error
measure_hold(^Observer, ^Originals, mem.Allocator) -> dd.Error
measure_sample(^Observer, Cut, u32, ^Image) -> dd.Error
measure_source(^Observer, ^local.Release_Source, u8) -> dd.Error
measure_walk(^Observer, ^n.Engine_Stage_Copy, ^Image) -> dd.Error
measure_run(^Session, ^Admission, ^Observer, Fault, ^Ledger) -> dd.Error
measure_extract(^Ledger, ^Originals, ^Facts) -> dd.Error
measure_compare(^Selection, ^Facts) -> (Comparison, dd.Error)
measure_check_engine(Case_ID, ^Originals, ^Ledger) -> dd.Error
measure_release(^Session, ^Admission, ^Observer, ^Fixture, ^Ledger) -> dd.Error
```

* `measure_select_darwin_test.odin` owns selection and pin checks.
  `measure_fixture_darwin_test.odin` owns Fixture (handles, locks,
  creation journal, immutable Originals with seed bytes, independent pins,
  planned records, baseline, G, inert keychain and paths).
  `measure_admit_darwin_test.odin` owns Admission (backing bytes,
  decoded baseline, inspected bundle, Open, projection, expected, input).
  Assemble independent expectations before comparing native returns.
* `measure_observe_darwin_test.odin` owns Observer's separately opened
  descriptor set and scratch. Image owns the sampled P, sentinel and up
  to eleven copy nodes, with presence, paths, parent edges, sorted raw
  listings, complete stats, metadata and byte evidence. Use checked
  allocator-backed storage for variable bytes. No call to local or n
  readers for these observations. Test these files first in parallel
  with selection and the engine comparator using independent literal
  vectors and hand-created trees. No substitute success callback.
* `measure_engine_darwin_test.odin` owns fixed Session, owner, callback
  data, effects and fault delivery. `measure_compare_darwin_test.odin`
  owns extraction, comparison and independent literal E expectations.
  `measure_entry_darwin_test.odin` joins them last. Neither Selection
  nor expected results, counts or verdicts reach the driver. Fault
  selects one intervention using site, actual effect and one-based local
  occurrence. Use (Engine, Sign_Storage, 1), (Engine, Private_Copy, 1)
  or (Copy, Private_Copy, 12) for Cancel_9, Cancel_8 or Veto_12.
  Other cases use (Invalid, None, 0) and no current injection.
  Normal operations depend on live operands. Existing is
  provisioned before Initial, baseline controls change only the open
  argument. No callable control can authorize continuation past effect 9.
* Ledger owns an ordered bounded array (1,024 event records plus separate
  image and payload storage), first failure and first cleanup, and
  overflow/missing flags. Each record has u32 sequence, parent entry
  and paired entry index, typed call tag and entry/return phase, Site,
  u16 per-call, per-step and nested ordinal, actual boundary or explicit
  absence, raw clock triplet, operand/result union keyed by call with the
  exact [Engine_Effects types](../../odin/desktopimage/native/engine_types.odin),
  identity tokens for pointers, raw outcome and separate forwarded outcome,
  delivered fault and sample references. Include open, engine, callbacks,
  native forwards, contain and close independently. Keep observed errno,
  delivery outcomes, primary and cleanup, earlier and simultaneous defects.
  No access to internal normalization. Record visible normalized returns
  separately from expected mappings. Fail closed on missing pairs,
  overflow or reentry, preserving cleanup capacity. Do not count an
  observer call as an engine event.
* Extract only from completed actual spans and matching immutable inputs.
  Bits 0 and 1 denote physical and cancellation respectively. Require
  checked={0,1}, different=missing={} for these two correlations, plus
  independent engine and preservation checks. Retain the full ledger
  even on failure. A planned native refusal is data, while a non-None
  measure_run error denotes a harness failure. Controls compare their own
  outcomes only. Missing observations never compare equal as false.
  No acceptance flag can be derived from Comparison.

## Native path and reachable offsets

Use the [public signatures](private-copy-consumer.md#one-native-call-path-two-tests)
unchanged. Call n.source_walk_open once with fixed owner, workspace,
store, P, &projection, &original, &input, session, nested current and
containment permission. Open validates engine input, derived paths and
P before source admission. The latter checks request, input, projection,
grant and expected pins before baseline validity. On clean open invoke
`n.engine_produce(&input, &effects)` once. No manual step or direct-case
extra currents. The engine revalidates authority, stage, policy, paths,
required callbacks and source pins before consumption.

Bind effects.data to Session. Use typed consume, engine current, keychain,
read_source, copy_source, walk_stage_copy and cleanup. Populate **all**
other slots with counted typed traps returning empty values and
Refused/Invalid/None, including preflight, execute, measure, walk_app,
signature, read_set, write_record and close_candidate required for entry.
No tool starts. Compare full G before marking the fixture nonce consumed
once. Every current checks actual full boundary, consumed G, retained
leases and named roots, original nodes, cancellation and positive
nondecreasing before <= sample <= after < G.deadline < R.deadline across
both current adapters. Return original G, sample and Complete/None/None
only if live. At an injected refusal return empty grant, zero time and
Refused/Cancelled/None, retaining actual clock evidence separately.
Never extend deadlines. Independently check containment custody against
the original Private_Copy boundary even after cancellation. No fresh
grant, lock acquisition or recursive native call from either check.

Forward actual arguments with **&owner** as data to n.source_walk_read_source
twice with the same expected pointer, n.source_walk_copy_source with the
exact second returned pointer, and n.source_walk_stage_copy. At 6 supply
one separate inert n.Keychain_Observation from the independent signing
binding with unique_developer_id, trusted_chain, signing_access and
notary_access true as synthetic inputs only. Steps 3..5 check stored
source presence, with no separate reader callbacks. Compare inside the
forwarders before releasing success. A failed check stops forward work
and fails this experiment even if the final status otherwise matches.

Count all forward current **entries** from one, retaining separate paired
returns. Columns below follow [engine_produce](../../odin/desktopimage/native/engine_produce.odin)
and [engine_complete](../../odin/desktopimage/native/engine_state.odin).
The last column is the completion check before the private commit.

| effect | engine entry | body in order, global current numbers | completion |
|---|---:|---|---:|
|1 Produce_Grant|none|consume once|1|
|2 Build_Argv|2|read 3..8|9|
|3 Darwin_Stage|10|none|11|
|4 Creation_Pins|12|none|13|
|5 Source_Custody|14|none|15|
|6 Explicit_Keychain|16|keychain|17|
|7 Source_Recheck|18|read 19..24|25|
|8 Private_Copy|26|copy 27..178, engine 179, walk 180..218|219|
|9 Sign_Storage|220|cancel on entry, cleanup|none|

Thus 17 engine currents and 203 nested (6+6+152+39), 220 total,
then 33 separate containment permissions. Each read has entry, three
delivery lease checks, post-read and final live. Preserve the short
fixture schedule in [case 1](private-copy-case-wire.md) only for these
nested calls. Native short progress, retry or added samples invalidate
this fixed comparison. Record deviations and stop safely. Never shift
the expected interval to fit the observations.

* Copy C1..152 maps to global C+26. Two stored pointer/comparison
  checks, five file hash currents in [source validation](../../odin/desktopimage/native/read_source_valid_darwin.odin),
  then parent current C8. C9 is the first outer check **before** its
  listing. C10..12 are the three [metadata currents](../../odin/desktopimage/native/read_create_darwin.odin),
  C13 the outer check after capture. Thus the second and third metadata
  samples are **C11/C12 = global 37/38**, positions 3/4 within the five.
  They follow sibling scan and creation metadata respectively. C14 starts
  Source's outer check, C15..17 its metadata currents. Require empty
  candidate through C16 (42), SOURCE present at C17 (43).
* Visit Candidate, Source, App, Contents, Plist, MacOS, CLI, Main,
  Storage, Resources, Icon. Five per capture plus six immediately per
  file (write, chmod, sync pairs) ends at C93. Reverse directories
  chmod first four and sync all six through C113. P sync is bracketed
  by C114/115, **after** descendants. File observation triples and
  all reopen pairs in forward order finish at C152. No evidence for W
  sync before SOURCE, post delivery or private pin publication.
* Walk J1..39 maps to global J+179. Eleven opens, recheck, five
  recheck/observe/recheck/compare triples of currents through J27,
  recheck J28, two gate lives J29..30 and final locked read J31..36,
  recheck J37, reverse temporary closes, copy check and final current
  J38..39 before edge checks. The private temporary, internal baseline
  and continuity results and hidden syscalls have no independent return
  observer. Require the public order and results only.
* Cleanup must receive the stopping boundary and planned mountpoint,
  zero set, attachment, invocation, subject, mountpoint ID, move flag,
  notary IDs, submissions and dispatches. Call n.source_walk_contain
  once even with zero set. On full copy require eleven reverse removals
  with three permissions each, before unlink and around parent sync.
  Check the actual remaining tree at each permission. After engine
  return call n.source_walk_close once, also on failed open. Close gives
  no permission and removes nothing. No callbacks after cleanup.

## Independent measurements

At Initial, each current and containment permission check custody and
originals against the first held observations. At minimum take deep images
before admission, C11, C12, C13 through C17, after copy, after walk,
stopping entry, cleanup entry, after contain, after close and delayed.
Keep repeated cuts separately keyed by event. For early stops use only
reachable cuts. Take an earlier P image at copy entry and C9 even on
Existing. Sample synchronously before returning or injecting a veto.
Use independent handles, never native owner internals.

Follow [the oracle](private_copy_oracle.py) for fresh directory positions,
component-by-component no-follow reopen from /, exact byte spellings and
F_GETPATH, held fstat and named no-follow fstatat before and after,
distinct identities, exact listings, bounded pread to EOF and rechecks.
Reject aliases, links, ACLs, flags, invalid names, route drift and foreign
devices. Compare full stable stats excluding atime, including signed
nanosecond times, birth, generation, modes, uid/gid, links and size.
Sample raw metadata twice including compression-visible names, permit
only stable optional provenance and compare tag, raw bytes and digest.
Retain sentinel inode and bytes and all original nodes. Use checked
widened arithmetic. Only the immediate parent may change size, mtime,
ctime and links at a child mutation. Require +1 for directory creation,
−1 for removal and the applicable existing file link convention and
inverse. Check unchanged siblings on both routes. No work name ever.

At C11 require sentinel alone and exact ENOENT. At C12 require exactly
one new empty candidate-<attempt>, euid, directory 0700, two links,
fresh nonzero inode on P's device, no alias to any original or sentinel.
Hold its independently opened descriptor through subsequent named checks.
Check C17's single empty 0700 SOURCE. Require exact completed tree at copy
return and unchanged through cleanup entry, candidate and SOURCE 0700,
Noko.app 0755 and eight literal descendants. Observe all eleven nodes
independently. During removal compare surviving edges and deleted names
separately, never reopening a missing node as its predecessor. After
successful containment require original P membership and link count,
allowing only the explained parent size/time changes. Capture residual
images even on uncertainty. These snapshots bracket a difference, not
the syscall count, uninterrupted custody history or a spent start.

Compare actual two source snapshots separately to original pins, target,
revision, full bundle, each member and every byte, and check
local.baseline_matches and local.release_source_same_continuity as
additional native results. Require distinct immutable snapshots and
disjoint byte ranges including the walk, nil directory slices, five
nonempty slots 1/3/4/5/7, exact role bytes, digests, lengths and modes.
Check walk.root against independently held **app** ID, compare walk and
disk to planned bytes independently and to the first complete disk image.
Recheck borrowed buffers before close. Preserve actual observations by
value or owned copy before they expire.

## Exact stop contracts

Freeze independent literal expectations from [transition](../../odin/desktopimage/transition.odin)
and [engine_stop](../../odin/desktopimage/native/engine_state.odin).
Compare every n.Engine_Result field. In every returned result here tool,
both notary IDs, submissions, submission_dispatches, produced, verified,
moved and receipt are entirely zero. All engine cases have one consume,
one inert keychain, two public reads, one cleanup, one contain, zero
traps. Every case has one open and one explicit close. The table assumes
no incidental IO, allocation or cleanup fault. A slash triple is status,
primary, cleanup. Counts include the refusing current.

| case | engine + nested currents | copy/walk | containment permissions | outcome |
|---|---|---|---:|---|
|Cancel_9|17 + 203 = 220|1/1|33|Refused/Cancelled/None|
|Cancel_8|14 + 12 = 26|0/0|0|Refused/Cancelled/None|
|Existing|14 + 21 = 35|1/0|0|Refused/Identity/None|
|Veto_12|14 + 24 = 38|1/0|0|Unknown/Cancelled/Recovery_Required|
|Nil_Base|0 + 0|0/0|0|open Refused/Authority/None|
|Empty_Base|0 + 0|0/0|0|open Refused/Identity/None|

For all engine rows require s.attempt=A, orig_stage=Stage_Bytes,
orig_install=A, requested=None, progress.custody=true, consumed=1,
count=cut=8, last=Private_Copy, stopped_at=Sign_Storage and
content.app=Stage_Bytes for Cancel_9. For the other three count=cut=7,
last=Source_Recheck, stopped_at=Private_Copy and empty content.
All unmentioned fields are zero, including tickets, mount, publication
and reconciliation. Require these additional fields and suffixes.

* Cancel_9 and Cancel_8 inject only on first engine entry current at
  the named effect, before preflight or copy respectively. Both take
  boundary_failure=true. Row op=Cancel, input={}, phase=Failed,
  reply=Failed, cleanup=None. Native Refused differs from the E reply.
  Cancel_8 leaves P unchanged. Both contain and close cleanly.
* Existing adds a fixture-owned exact candidate directory 0700 with
  recorded identity before Initial. Require that same empty directory
  unchanged throughout. Do not let the fixture's own absence check veto
  this control. C9 succeeds, then outer source_copy_list rejects the
  unowned exact match in [source_copy_scan_entry](../../odin/desktopimage/native/read_copy_scan_darwin.odin).
  No C10, mkdir interval, walk, or removal by the engine. Copy returns
  Refused/Identity/None. Row op=Complete, input request=(A,Private_Copy),
  outcome=(Clean,Absent,Absent,false), phase=Refused, reply=Refused,
  cleanup=None. Clean contain and close. This cannot witness occupied
  at a spent call or cover 0075.
* Veto_12 returns Refused/Cancelled/None only from C12 after independent
  observation of the new empty directory. No C13 or SOURCE. The walk
  fence retains the veto, capture reports possible creation and copy
  returns Unknown/Cancelled/None. The unpinned branch of
  [source_copy_contain](../../odin/desktopimage/native/source_cleanup_darwin.odin)
  returns Unknown/Recovery_Required/None. Forward that exact cleanup
  outcome. The provisional row is already Recovery, so no replacement
  Lost_Acknowledgement or successful Contain. Require op=Complete,
  input request=(A,Private_Copy), outcome=(Unknown,Absent,Absent,false),
  phase=Recovery, reply=Unknown, cleanup=Pending. Explicit close is
  Complete/None/None on clean descriptor release. Require the residual
  empty directory unchanged and fenced. No adoption, retry or deletion
  by fixture or engine. Preserve the suspect branch and report its path.
* Nil_Base and Empty_Base supply nil or a separate zeroed nonnil
  local.Release_Baseline only after all normal preparation. Open latches
  the source admission error in the walk owner's closed outcome. Close
  repeats it. No engine invocation, result, effects, consume, containment,
  cleanup or P change. Never substitute a zero Engine_Result.

## Ownership, controls and outstanding evidence

Keep the session, source walk owner and projection at fixed addresses.
Retain original descriptors, independent bytes, Open backing, projected
argv, inspected version, paths, input, callback data and allocator until
engine return and checked close. Never destroy borrowed sources or walk
slices. Freeze escaping bytes before callback return, including any trap
record. Release inspected version once with its original allocator.
Register each acquisition immediately. Release partial owners by pointer
exactly once in reverse dependency order, workspace before store. No
deferred assignment to returned errors. Check sizes before casts and
arithmetic, allocations and reserves, short IO, bounded EINTR, EOF,
sync, release and close. Never retry close. Keep cleanup independent on
failure, deny unsafe removals, record all residuals, release only proven
fixture creations by checked parent and identity in reverse order.
Keep lock custody through final observation and owned teardown. Check
descriptor and allocation balance. Release ledger storage last after
reporting, with release errors affecting final status.

Before integration require the coordinator to exercise the following.

* Independently mutate pins, ordinal, count, full suffix, audit linkage,
  valid shorter prefix, held/name substitutions and field coverage.
  Preserve the existing decoder and inventory controls. Mutate the
  independent seed, original baseline, creation stamp, role order, argv,
  paths, mask, request and policy digests, expected pointer and second
  pointer. Reach inner checks with separately pinned negative inputs.
* Change one side at a time for every compared field. Drop, repeat and
  reorder entries and returns, exchange engine and nested currents,
  shift cancellation or veto one occurrence, change grants, clocks,
  cleanup fields and empty result tails. Perturb sibling, provenance,
  links, listing, mode, identity with equal bytes, content with equal
  length, nil bitmap, buffers, post-close residue and delayed originals.
  Require the precise first site and forbidden suffix, including zero
  later calls. A prior refusal cannot discharge a later control.
* Check allocation failure at every acquisition, IO and close failures,
  timeout, unexpected starts and leak handling. Preserve first primary,
  cleanup and simultaneous differences. Report per case, trace/index,
  event span, field, expected and observed, unobserved owners and cuts,
  inventory and consumer revisions, seed and plan pins, final exit and
  complete log path. Incomplete evidence stays open. A clean test exit
  means only its named assertions held. Always report W
  `accepted=false`. No real approval, durable consumption, principal,
  registration, R6, barrier, initiated physical result, authorized
  Parents history, W stop or probe evidence follows.

The plan, seed pins, consumer, runtime observations and review remain
outstanding. Keep [all existing acceptance obligations](work-replay.md#controls-and-acceptance),
including both original corpora, W proofs and witnesses, E and Q gates,
bounded reads, direct case, custody, independent readers, mutations and
offline controls. Current production uses the ordinary source walk path,
not a new checked-read integration. No changes to scheduling, validation,
models or production. Coordinator owns scoped vets, dependencies,
importers, fatal bad memory, safety, sanitizers, source and mode checks,
independent review and final integration. No new state machine or exact
algorithm is proposed. Only a genuinely new machine requires a reviewed
Quint invariant, simulation, exhaustive check, isolated refutations and
current replay. Only a genuinely new exact algorithm requires a reviewed
Lean theorem and completed proof before implementation. No checks ran
for this design.
