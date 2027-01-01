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

## One diagnostic capture per distinct build

The earlier review cites imex189.log and imlink190.log, separate observations.
Request their original argv, ldstdout, ldstderr, binary link.d, link-deps.json
and roster.json if retained. The reported 82 objects, 45 external spellings
for 44 targets (libm.tbd and libSystem.tbd), 61 pins and 430 sources are leads
for none/replay only. No raw linker grammar or object lifetime follows from them.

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
   Give each target its own empty physical slot S under mode, set the three
   build temp variables to S and reserve D = S/link.d. Check actual object
   placement relative to -out too. Use the same layout for the future owner.
3. Candidate extra argv elements for this one build, subject to confirmation
   from the original invocation and pinned help, with D expanded once:

       -show-system-calls
       -extra-linker-flags:-v -Wl,-t,-dependency_info,D

   The second line is one Odin argument. Require driver verbosity reaching
   clang and trace plus dependency output reaching Apple ld. Verify quoting
   against the actual emitted operands, including paths with spaces and
   comma handling. Never execute printed text. If help documents object
   retention, record and use its exact supported spelling on this same call
   when needed for custody. No assumed switch, alternate linker or second link.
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

## Independent implementation slices

Private link_capture.py, added to BOUND_FILES. Frozen value signatures below
use T* for tuple[T, ...], Pair for (Path, Path), ID for held.identity's tuple,
and Row for (int offset, int tag, bytes payload). Link is the validated v1
link projection with literal field names. Errors raise Rejected before publication.

~~~
Slot = (root: Path, binary: Path, graph: Path, dep: Path)
Link = (linker: Input, sdkAliases: Pair*, librarySearch: Path*,
        absent: Path*, objects: str*, inputs: Input*)
Trace = (driver: bytes*, ld: bytes*, rows: Row*, loaded: Path*)
Hop = (path: Path, id: ID, text: bytes)
Lookup = (operand: Path, hops: Hop*, parent: Path, parent_id: ID,
          missing_suffix: str*, physical: Path | None)
Snapshot = (files: Mark*, lookups: Lookup*)
Capture = (label: str, trace: Trace, external: Snapshot, retained: Mark*)
observe(files: tuple[Input, ...], paths: tuple[Path, ...]) -> Snapshot
parse(log: bytes, dep: bytes) -> Trace
compare(cmd: Command, slot: Slot, link: Link, trace: Trace, before: Snapshot) -> None
~~~

1. **Filesystem observations first.** Factor _stage_marks' streaming Mark check.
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
   Record st_nlink on every identity including interpreter, compiler and SDK.
   Multiple regular links block admission pending separate per-file review.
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
   against D by observed role, retaining duplicates before v1 projection.
   Bind response/file lists and expand only with reviewed retained bytes.
   Match exact ordered librarySearch, sdkAliases map, absent inventory, object
   names and physical inputs with pins. Account for every raw-to-physical
   mapping. If D omits misses, require independent complete candidate lists
   for the observed search order through each winner, with no-follow absence
   checks for earlier alternatives. Unexplained default searches, missing
   selection evidence or ambiguous records leave that profile closed.
3. **Join only after sample review.** In owner_plan merge link.inputs into
   pinned command inputs with conflict checks. Declare binary, graph and D
   first in outputs, then every stable retained object or other reviewed
   output. Mark the physical mode directory as build-slot base for relative
   names including S. Require each generated path absent before use, private
   to that command and identified by actual driver operands and linker reads.
   Compare exact slot changes. For compiler-deleted temporaries retain the
   exact names and occurrences from both channels, prove private empty origin
   and recheck absence after exit and at finish. Never describe these as
   retained files. If names cannot match v1 or custody requires unavailable
   bytes, stop for review. No basename matching or blanket .o exception.
   In OrderedDispatch.invoke observe before super once, compare after exit
   in _check_invocation alongside verify_dependencies before _built_marks.
   Require outcome zero, private intact merged log and exact ordered outputs.
   Match external snapshots to stage entry, immediately before and after
   each build and after finish inside custody. Reopen retained marks then.
   Bind each Capture and raw descriptors to the ordinal journal and aggregate.
   Owner holds files through closure, closes descriptors on every path and
   latches failures. Sampling assumes exclusive stable tools and workspace
   throughout, cannot detect transient substitution restored between checks.

## Admission

Test each slice independently. Mutate same-byte inode, link count, SDK hop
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
