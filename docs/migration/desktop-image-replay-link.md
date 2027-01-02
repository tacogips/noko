# Ordinary image replay build closure on Darwin

Priority 1 of review-image-owner-stage.json at ca5c5097f. Extend only the Python
owner in [replay](../../tests/desktop_image/replay/) under the
[integration contract](desktop-image-replay-integration.md#4-native-execution-and-mutation--planning-and-refusal-tests-ready-now).
Keep stage authorization unconditionally closed, main, replay-only, shared Dispatch,
routing and v1 records unchanged. All sample and stage results retain accepted=false.

**Invariant.** Before publishing a binary mark, the one successful command for
(mode, target) must account for every observed tool, argument, lookup, object,
input and output against independent review. Its retained evidence and the
external selection must still agree at closure. Missing observations block use.

## What the retained samples establish

Readback of imnames305b and incoming/witness at b71aef2486 (none/replay
only) rules out fixed v1 object names. Each driver listed 82 unique paths.
After replacing just the temp parent and output prefix, zero names agree.
Removing the final hex token for diagnosis gives equal module multisets in
different orders. Both 39,769-byte exports have the same SHA-256, 430
source_files and empty load_files. Neither export maps objects to packages.

In the second build the driver and verbose absolute ld object operands agree
in sequence after decoding their respective quoting (including ld's escaped
dollar). All 82 complete paths occur once each in ldstdout and link.d inputs.
The log's False compares lists. Trace order differs from operand order.
The 55,997-byte link.d contains a 0x00 version (ld-27200, embedded LF before
NUL), 168 0x10 inputs, 290 distinct 0x11 misses and one 0x40 output equal
to -out, with NUL-terminated payloads. Beyond the objects there are 85 stub
reads (41 spellings twice and three once) and one runtime archive. The
411 trace lines include 44 stub spellings once each and 285 named members
of that archive. Thus whole-channel count equality would be wrong too.
These split streams establish neither merged grammar nor retention, tool
identities or current pins. The earlier 45 external spellings for 44 targets
(libm.tbd and libSystem.tbd) and 61 pins remain leads.

Each build links one `builtin` object whose package the export does not list:

| Evidence | First build (imex189) | Second build (imlink190) |
| --- | --- | --- |
| Object | `preflight-builtin-16e5086b0.o` | `link-closure-builtin-12638f910.o` |
| Driver object operand | 73 of 82 | 73 of 82, also in the ld command |
| ld trace and link.d | Not captured | Trace line 82 and one link.d record |

The equal operand position is seen in two samples only and is not a rule. The
430 sources have 79 distinct parents, none named builtin. base/runtime holds
core_builtin.odin, which has its own object `runtime-core_builtin` in both
builds. Nothing therefore supports assigning builtin to base/runtime. Why
the compiler emits it is not established here.

Comparing the other 81 literal modules with the listed paths by reading gives
this inventory. It is a lead for review: the core, base and vendor package
declarations were not read, and a name alone proves no mapping.

| Literal module form | Objects | Listed source that could explain it |
| --- | --- | --- |
| No hyphen, such as `main`, `sysinfo`, `quint_odin` | 30 | One package directory each |
| `runtime-STEM`, including `entry_unix` and `procs` | 20 | base/runtime/STEM.odin |
| Other `NAME-STEM` | 20 | STEM.odin in the directory for NAME |
| `NAME-STEM$N` | 11 | The same STEM.odin, whose unsuffixed module is also present |

The suffixed modules are `runtime-internal$1`, `strconv-zmij$1` and `$2`,
`compress_lzma-common$1` and `$2`, and `compress_deflate-deflate$1` to `$6`.
What the compiler places in them is unknown. Stems do not name every file:
fmt has doc and fmt_os modules but none for fmt.odin. Many listed packages,
such as core/encoding/json and core/sync, have no evident object. The startup
and runtime units seen here thus have a source candidate, and builtin is the
only module without one. No other target and no speed build was observed.

## Proposed review format and correspondence

Keep the literal v1 validator, fixtures and refusal behavior. Submit a
separately reviewed strict v2 format with the same pins, revision, gitlink
and policy checks. The minimal correction is an explicit kind per object
group, a list of exported packages and an exact version join.

**Version join.** A v2 index has version 2. Under it builds must have version 2
and diagnostic, profile, rosters, transcripts and comparisons version 1. Any
other combination refuses, including v2 builds under a v1 index. Add separate
v2 validate and load_index entry points. Leave validate(), builds(), link()
and load_index() for v1 unchanged, and give v2 every check that they make.
The caller selects the version explicitly and every consumer, including
_stage_references, uses the same one. No fallback or retry as v1.

**Package list.** In v2 links replace objects with packages and objectGroups.
packages is a nonempty array of exact `{packageDir, packageName}` rows, one
for each distinct parent of source_files and no others, whether or not it
emits an object. Use canonical absolute physical directories under the pinned
checkout, vendor or toolchain and the exact declared names, reviewed against
the pinned source bytes. This list exposes equal names in two directories
and listed packages without objects.

**Object groups.** objectGroups is a nonempty array of two exact row shapes:

| kind | Exact fields | Identity |
| --- | --- | --- |
| `package` | `{kind, packageDir, packageName, module, count}` | One packages row and its nonempty source_files subset |
| `compiler` | `{kind, module, count}` | The compiler digest and version, mode and target of this build |

module is the literal complete emitted part, including hyphens, underscores
and any `$1`. count is a positive integer. The counts of both kinds together
sum to 1..4096 per mode and target, with exact subtotals per package and for
the compiler kind. A driver path reveals only the module, so each module
occurs in exactly one row across both kinds. A module that two packages
could explain blocks the profile.

Each package row needs independent review of its module against those sources
and compiler evidence of how that module is emitted. This includes every `$N`
module, which gets its own row and no derived owner. The row binds the whole
source subset of the package and claims no single file. Never infer identity
by splitting a module name or assume every imported package emits one object.

Compiler rows must equal, in both directions, a literal COMPILER_MODULES
entry in the reviewed bound v2 schema source. Its key is the compiler SHA-256,
compilerVersion, mode and target, its value the exact modules and counts.
The full version line of capture step 1 is still required before the build.
An absent key blocks that profile, even if the record has no compiler rows.
A key reviewed to have no such modules is present with an empty value.
The table starts without keys. The only candidate from the samples is builtin
with count 1 for none/replay. Assume nothing for the test targets, speed or
another compiler.

Adding an entry needs both of these, reviewed independently of the record
that uses it and of the owner build being judged:

1. The compiler source at the revision reported by the pinned binary, showing
   where a module without package source is created, its literal name and the
   condition for it. Record how that source is tied to the binary digest.
2. An authentic capture for that exact key with the object retained, so its
   bytes, digest and one-to-one records can be inspected.

The two retained builds supply only names and counts for this purpose. The
supplied files hold no object bytes and predate the current pins. If either
item is missing or they disagree, the profile stays closed. An unexplained
module is never a compiler row.

Refuse a compiler row whose module equals any listed packageName, the last
component of any packageDir or any package row's module. Refuse a package
row without a packages entry and exported sources. Assigning builtin to
base/runtime therefore fails: it repeats the module or omits the required
compiler row. Keep raw sample names with sample evidence. No future object
name or digest is a pin. Both kinds follow every path, order, single-use and
custody rule below without exception.

Within the reviewed object operand block only, match each canonical absolute
driver path against the entire approved layout. The observed candidate is
`S/odin-<six ASCII alphanumerics>/<exact output name>-<literal module>-<hex>.o`
with one common fresh parent and a nonempty lowercase hex token. Freeze
actual bounds and placement from retained-output samples before use. Validate
raw spelling before Path conversion. Reject aliases, escapes, extra components,
wrong prefix, ambiguous parses and repeated paths. Look up each literal module
in its one reviewed row. Refuse a module without a row and compare the count
of every row, used or not. Number occurrences within a group in actual driver
order. Require ld to repeat the exact object vector in order. Join each
occurrence to exactly one trace line, one D input and one retained file by
the **whole identical path**, including parent and token. Consume every
occurrence on each side, rejecting duplicates, leftovers and substitutions.
Retain all original indices, offsets and bytes. Only the cross-build group
comparison and the independent object enumerations permit permutations.
Never reorder argv, search precedence or surrounding options to get a match.

## One diagnostic capture per distinct build

1. First collect the exact physical Odin version and build help, selected developer
   directory, xcrun SDK path and clang/ld selections, Apple tool versions and help
   relevant to tracing. Reuse intact matching captures. Require verify_version
   with absolute invoked path followed by ` version dev-2026-12-nightly:709b1cf\n`,
   empty stderr and zero exit, plus the independent executable pin.
   Inventory the shims and selected tools separately. Include the prior LLVM,
   zstd, shell, xcrun, xcodebuild, linker libraries, SDKSettings and system
   version inputs. Follow otool -L dependencies and actual reported runtime
   and LTO paths. Record unresolved dynamic loads as gaps. Neither that list
   nor xcrun proves which program ran. Record lstat counts before strict reads.
2. After separate coordinator approval use a build-only diagnostic with the
   same Command factory and dispatch._foreground in a fresh work directory.
   Save the request before launch and check the outcome and outputs directly.
   Dispatch requires producers, so never instantiate it for discovery.
   No formal work, tests or binary use. Reuse check.foreground for version.
   Use check_modes policy once (none, plus speed only under release policy),
   in owner_plan order replay, desktopimageTests, replayTests. Share the none
   sample across identical requests. Keep the version preflight per mode.
   Use fresh private run/mode under coordinator .raven storage, prepare_mode,
   environment(directory), ROOT cwd, unchanged output and graph paths, 180 s,
   all _build_argv flags including test defines and both dependency categories.
   Give each target a fresh empty physical 0700 S = run/mode/slots/TARGET,
   restrict its absolute spelling to ASCII letters, digits and /._-,
   set TMPDIR, TMP and TEMP to S for this build alone and reserve D = S/link.d.
   Check actual object placement relative to -out too. Use the same layout
   for the future owner.
3. Candidate extra argv elements for this one build, subject to confirmation
   from the original invocation and pinned help, with D expanded once:

       -show-system-calls
       -extra-linker-flags:-v -Wl,-t,-dependency_info,D

   The second line is one Odin argument. Require driver verbosity reaching
   clang and trace plus dependency output reaching Apple ld. Verify quoting
   against the actual emitted operands, including paths with spaces and
   comma handling. Never execute printed text. If help documents object
   retention, record and use its exact supported spelling on this same call
   for custody. No assumed switch, alternate linker or second link.
4. Retain request, exact environment, revision, gitlink, policy, tool pins,
   outcome, numeric exit, complete merged child.log path and bytes, executable,
   graph, raw D and before/after directory inventories, including leftovers.
   Bind sizes, identities and SHA-256. Dispatch merges stderr into stdout.
   Require real samples of every line including banners, warnings, escapes,
   response files, final LF and any interleaving, plus every D record with
   byte offset, tag, payload and terminator. Capture each target even when
   its source directory repeats. A failed or partial sample stays diagnostic.
   Review these bytes offline, without another compilation or formal command.
   Discovery cannot supply its own prior pins or replace a future owner build.
   Review none/replay first before either test target. One coordinator slot,
   one build at a time, at most three per policy mode, speed only for release.
   No extra naming or link build. Keep failures. A repeat needs separate
   approval and reason, never an identical retry after timeout.

## Independent implementation slices

Private link_capture.py, added to BOUND_FILES. Frozen value signatures below
use T* for tuple[T, ...], Pair for (Path, Path), ID for held.identity's tuple,
and Row for (int offset, int tag, bytes payload). Link projects validated
v2 fields. Group.package is None exactly for kind compiler. Errors raise
Rejected before publication of usable results. Slices 0 and 1 use neither
Package, Group nor Link and do not wait for the v2 review.

~~~
Slot = (root: Path, binary: Path, graph: Path, dep: Path)
Package = (packageDir: Path, packageName: str)
Group = (kind: str, package: Package | None, module: str, count: int)
Link = (linker: Input, sdkAliases: Pair*, librarySearch: Path*, absent: Path*,
        packages: Package*, objectGroups: Group*, inputs: Input*)
Load = (offset: int, path: Path, member: bytes | None)
Trace = (driver: bytes*, ld: bytes*, rows: Row*, loaded: Load*)
Object = (group: Group, occurrence: int, driverIndex: int, ldIndex: int,
          traceOffset: int, depOffset: int, file: Mark)
Hop = (path: Path, id: ID, text: bytes)
Lookup = (operand: Path, hops: Hop*, parent: Path, parent_id: ID,
          missing_suffix: str*, physical: Path | None)
Snapshot = (files: Mark*, lookups: Lookup*)
Capture = (label: str, trace: Trace, external: Snapshot, retained: Mark*, objects: Object*)
build_command(compiler: Path, package: Path, mode: str, target: str,
              slot: Slot, inputs: Input*, extra: str* = ()) -> Command
collect(run: Path, revision: str, mode: str, target: str, compiler: Path,
        tools: Path*, mutations_root: Path, fixture: bytes) -> Path
observe(files: tuple[Input, ...], paths: tuple[Path, ...]) -> Snapshot
parse(cmd: Command, log: bytes, dep: bytes) -> Trace
compare(cmd: Command, slot: Slot, link: Link, trace: Trace,
        before: Snapshot, retained: Mark*) -> Capture
~~~

0. **Closed collector can start now.** It needs no schema reader. Put
   build_command and collect in check.py using private link_capture helpers
   and test_link_capture.py. Factor owner_plan's exact target table and
   flags. Empty extra must yield identical Commands for all modes and targets,
   including environment and two outputs. Leave _build_argv defaults and
   replay-only build untouched. Only the capture branch uses S, adds D and
   appends the two exact arguments above derived from S, plus retention
   only after pinned help review. No caller-supplied arbitrary flags.

   First statement of collect raises Rejected, with no CLI route. Exercise
   its private body synthetically. For one approved pair derive paths from
   the table, check clean revision, policy, safe paths and fresh directories,
   refuse used slots or existing outputs, request or record before launch.
   Record observed tool marks, never promote them to pins. Call _foreground
   once for the build. Preserve outcome.json even on exception, actual exit
   if available and complete log path. Write one exclusive link-diagnostic
   record with accepted=false and return its path on diagnostic success.
   Leave the collector closed until separately authorized. It can collect
   raw evidence for the proposed format without accepting v2 inputs.
   Keep every object path raw and classify no module, including builtin.
   Retain failure evidence before propagating errors, including interruption,
   timeout, nonzero exit, missing or empty products, unexpected slot entries
   and overflow. Limit log, D and graph separately to 16 MiB, never truncate
   to fit. Inventory and hash simultaneous outputs without interpreting
   link bytes. Decode only the existing compiler export. No binary use.

1. **Filesystem observations can start independently.** Factor _stage_marks' streaming Mark check.
   Use held.directory and dir_fd no-follow stat at each component. For aliases
   retain raw readlink bytes between equal lstats, expand relative to the real
   parent, check each hop and final physical identity. Reject cycles, changed
   chains and unreviewed indirections. Include the observed versioned SDK
   spelling (previously MacOSX27.3.sdk), physical target, developer selection,
   framework and library roots and file aliases. Preserve both raw spellings
   sharing a target, hash each distinct physical pin once per observation.
   Only ENOENT at the first missing component witnesses absence. Keep the
   existing prefix and entire remaining suffix. A dangling candidate, access
   error or non-directory is no such witness. Check even absent search roots.
   Record device, inode and st_nlink for every tool including interpreter,
   compiler, SDK and each clang, ld, xcrun and xcodebuild shim before strict
   admission. Check both multiple links and shared (device, inode) across
   distinct pins. Either blocks admission even for identical bytes. Any
   exception needs separate review naming exact system paths, shared identity
   and counts across both _stage_marks and proof_dispatch._resolved checks.
   No exception here for shims, sources, evidence, compiler or products.
   Never switch pinned inputs to plain paths or relax evidence single-link checks.
2. **Pure readers next.** Freeze exact sample-derived grammar and literal
   tool/target-specific argument templates in reviewed bound source, keyed by
   tool pins, mode and target. Substitute only checked path positions. Parse
   bounded raw bytes via _intact, LOG_LIMIT for log, graph and D, preserving
   all v1 limits. Confirm whether D uses NUL-terminated version, input, missing
   and output records and freeze actual tags, order and multiplicities first.
   Test every proper prefix against the complete expected inventory, plus
   appended records, changed terminators, duplicate events and size limits.
   Require full consumption, one matching link, driver and selected absolute
   ld invocation, SDK, target, ordered explicit and implicit searches, framework
   options, runtime, every loaded path and intended output. Cross-check trace
   against D by observed role. Bind exact per-spelling D multiplicities,
   trace multiplicities and ordered archive member names to the reviewed
   template and pinned archive. Require every miss and output in D.
   Preserve D record order independently (including any reviewed lexical
   ordering of generated paths). Never infer search order from sorted D.
   Compare merged samples to the split streams. Permit only reviewed
   interleavings of complete classified lines preserving each required
   sequence, with the object enumeration rule above. Reject broken, unknown,
   ambiguous or surplus lines and a second command.
   Bind response/file lists and expand only with reviewed retained bytes.
   Match exact ordered librarySearch, sdkAliases map, absent inventory,
   object groups and physical inputs with pins. Account for every raw-to-physical
   mapping. If D omits misses, require independent complete candidate lists
   for the observed search order through each winner, with no-follow absence
   checks for earlier alternatives. Unexplained default searches, missing
   selection evidence or ambiguous records leave that profile closed.
3. **Join only after sample review.** In owner_plan merge link.inputs into
   pinned command inputs with conflict checks. Declare binary, graph and D
   first in outputs, then every other fixed reviewed output, including a
   cache only by exact name and role if observed and approved. Update the
   two-output unpacking and preserve exact planned output checks. Dynamic
   object names cannot be predeclared to Dispatch. The owner separately
   inventories the entire initially empty held S after the same invocation.
   Require exact directory changes, including each object as a simultaneous
   output beside binary, graph and D. Reject all unaccounted entries.
   Stream each nonempty regular single-link object through no-follow custody
   with matching named and open identities before and after reading. Bind
   its actual full path, distinct identity, size and SHA-256 in Object.file.
   Missing or compiler-deleted objects leave custody open even if all four
   path channels agree. Neither a trace digest nor another build supplies
   the bytes. Stop for review if the pinned compiler cannot retain them.
   In OrderedDispatch.invoke observe before super once, compare after exit
   in _check_invocation alongside verify_dependencies before _built_marks.
   Require outcome zero, private intact merged log and exact ordered outputs.
   Match external snapshots to stage entry, immediately before and after
   each build and after finish inside custody. Recheck prior slot inventories
   and reopen and rehash retained marks including objects through closure.
   Bind each Capture and raw descriptors to the ordinal journal and aggregate.
   Owner holds files through closure, closes descriptors on every path and
   latches failures. Record the assumption of exclusive stable tools, SDK,
   search roots and workspace throughout. Sampling cannot detect transient
   substitution restored between checks.

## Admission

Test each slice independently. Cover unchanged plans, all prelaunch refusals
and synthetic child outcomes above, including success with accepted=false.
Require separate schema review before implementing v2. Beside a passing
synthetic record with one compiler row, each of these must refuse for the
intended reason:

- builtin missing from the driver, ld, trace, D or retained files, each alone;
- a second builtin object, and a duplicate builtin replacing a package object
  at the same total;
- builtin as a package row of base/runtime, with and without the compiler row;
- a compiler row for an unexplained module, `runtime-entry_unix`, a `$N` module
  or a listed package that emits no object;
- a compiler row missing, surplus or with another count than COMPILER_MODULES;
- an absent table key, including one that differs only in compiler digest,
  version, mode or target;
- a listed builtin package directory or declaration beside the compiler row;
- a package row without sources, a packages row missing or surplus, and one
  module in two rows of the same or different kinds;
- missing, extra or null fields and an unknown kind in either row shape;
- every wrong combination of index and record versions.

The v1 fixtures, results and refusals stay unchanged. Gate readers, comparison
and owner join on independent authentic readback for the applicable pins,
mode and target, including merged bytes, D, package mapping, shim identities,
slot contents and retention. Exercise reordered object enumeration with
unchanged argv correspondence, duplicate-for-missing swaps at equal total,
changed package or split suffix, path token mismatch, ld operand permutation,
lost repeated stub read, changed archive member and undeclared cache.
Mutate same-byte inode, link count, SDK hop
and target, missing ancestor and /opt/homebrew/lib/libm.tbd at each boundary.
Exercise shared targets, dangling links, denied reads, malformed or truncated
logs and D, unknown tags, wrong ld behind a correct shim, reordered search,
extra framework, omitted archive, swapped modes, escaped or stale objects,
changed retained output and failed close. Drive synthetic stage through all
three builds per policy mode, require refusal before consumption or aggregate
as applicable and preserve the existing hardlinked compiler refusal.
Require independent review of code, actual samples and matching pinned records.
Keep transcript, metadata, formal, native, fault, safety and final gates open.
Parsing and equality add no machine or exact algorithm. New retained control
would require reviewed Quint invariants and replay, new exact algorithms a
reviewed Lean theorem and proof before implementation. No verification ran.
