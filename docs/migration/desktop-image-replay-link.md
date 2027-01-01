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

## Proposed review format and correspondence

Keep the literal v1 validator, fixtures and refusal behavior. Submit a
separately reviewed strict v2 index selecting builds v2 and the other five
unchanged v1 records, with the same pins, revision, gitlink and policy checks.
No fallback or mixing within builds. Only replace link.objects in v2 with
objectGroups, a nonempty array of exact rows
`{packageDir, packageName, module, count}`. Use a canonical absolute physical
package directory, exact declared name, literal complete emitted module part
(including hyphens, underscores and any `$1` etc.), and positive integer
count. Require unique group keys, sum 1..4096 per mode/target, exact per-package
subtotals and total. Bind each package to its reviewed source_files subset
by parent and declaration under the pinned checkout, vendor or toolchain.
Review the module correspondence independently against those sources and
compiler evidence. Never infer package identity by splitting a module name
or assume every imported package emits one object. Ambiguous mappings,
including a module shared by indistinguishable packages, block that profile.
Keep raw sample names with sample evidence. No future name or digest is a pin.

Within the reviewed object operand block only, match each canonical absolute
driver path against the entire approved layout. The observed candidate is
`S/odin-<six ASCII alphanumerics>/<exact output name>-<literal module>-<hex>.o`
with one common fresh parent and a nonempty lowercase hex token. Freeze
actual bounds and placement from retained-output samples before use. Validate
raw spelling before Path conversion. Reject aliases, escapes, extra components,
wrong prefix, ambiguous parses and repeated paths. Compare counts by full
group key to review. Number occurrences within a group in actual driver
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
v2 fields. Errors raise Rejected before publication of usable results.

~~~
Slot = (root: Path, binary: Path, graph: Path, dep: Path)
Group = (packageDir: Path, packageName: str, module: str, count: int)
Link = (linker: Input, sdkAliases: Pair*, librarySearch: Path*,
        absent: Path*, objectGroups: Group*, inputs: Input*)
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
Require separate schema review before implementing v2. Gate readers, comparison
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
