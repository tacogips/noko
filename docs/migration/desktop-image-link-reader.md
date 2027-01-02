# Darwin link reader, Slice 2a

At 330d03841, implementable **after independent design review** as private
offline Python helpers and tests only. Follow [Slice 2](desktop-image-replay-link.md#independent-implementation-slices)
and the [ordinary owner](desktop-image-replay-integration.md). One invariant
governs this cut. For the independently selected historical case, every
byte belongs to exactly one expected field at its exact position, every
occurrence has its prescribed counterparts, and all channels end together
with their inventories exhausted. A success describes a split witness only.
It cannot yield a build mark, Capture, approval, or authority to launch.

Keep collect's first-statement refusal, stage authorization, accepted=false,
owner_plan, main, replay-only, Dispatch, routing, both dependency categories,
v1 validation and all existing limits and refusals unchanged. No production
profile, generic tokenizer, CLI, discovery, filesystem observation, merge
adapter, v2 schema or object attribution in this cut.

## Independent literals

The files below are in the supplied .riela/incoming/witness directory.
Sizes and SHA-256 identify the reference bytes for offline review. Never
follow a path in them. Reconstruct from the tables here in bound source,
without importing incoming files at runtime. The independent test oracle
must reproduce these sizes and hashes, including spaces and line endings.
The JSON and graph pins identify context, outside the binary and line readers.

~~~
    1950 args.json
   39769 dependencies.json
   28847 ldstderr
   60902 ldstdout
   39769 link-deps.json
   55997 link.d
    2117 linkargs.json
   13920 stderr
       0 stdout
  243271 total
5aeb3f37d407e0c8f3884914c229366426d85426173ed885a0949e00a59efe28  args.json
858295eef474f97b590c4a8480efc3ffb14c6094e567159dba7a82e06ad44432  dependencies.json
de38b13b321a2db8fdf389c2bac0f49bf5c047c74f1e3acab6d48cad0cedfa27  ldstderr
8a0aa4ffea5def43092be73202adae03e81bfed292b398395e23318695f998cf  ldstdout
858295eef474f97b590c4a8480efc3ffb14c6094e567159dba7a82e06ad44432  link-deps.json
13351337ceb98e772d9504b35535b9774f1cd0c4ae9d3582d36e213b7c06ad49  link.d
1660ea9d67c974062cb1c0cd39e34d0e50892c673f98bcc5481ec5247a45e913  linkargs.json
eb9645a11885a152db71015e68a73240279adee1ec431ac7163daac2375494e1  stderr
e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855  stdout
~~~

imex189.log and imlink190.log report exit 0 at
b71aef2486a1f58b642deea21eb588c166e1f4c0, none/replay. The former reports
compiler digest 5b09fae2e18af1c678cc3a3493ccdf57a071921587bb56c0eb190f6915c3a222.
The version reports use a different invocation spelling from argv[0].
Neither proves today's selection. imnames305.json and imnames305b.log
distinguish two object vectors. The latter's False is order-sensitive.
Both exports contain 430 sources and zero loads. They give no object map.

Use the following byte macros, expanded recursively once per reference.
All text is literal ASCII. Braces denote substitution only. P is the
args.json control with stderr and empty stdout. L is linkargs.json with
ldstderr, ldstdout and link.d. Never combine their channels.

~~~
R=/Users/taco/noko-recovery-20261227-0838.1rUWluyB/finish-20261231/irimi183
W={R}/.raven/imex189.AOQNG70T/witness
C=/Volumes/NVME 4TB/builds/mise/installs/odin/dev-2026-12/odin
X=/Applications/Xcode.app/Contents/Developer
K={X}/Platforms/MacOSX.platform/Developer/SDKs/MacOSX27.3.sdk
T={X}/Toolchains/XcodeDefault.xctoolchain/usr
A={T}/lib/clang/21/lib/darwin/libclang_rt.osx.a
D={W}/link.d
B_P={W}/preflight
G_P={W}/dependencies.json
O_P={W}/tmp/odin-3iOn6n/preflight-
B_L={W}/link-closure
G_L={W}/link-deps.json
O_L={W}/tmp/odin-6l4d2Q/link-closure-
~~~

B,G,O take the selected suffix. The request argv template below has
one element per line. Drop only the last element for P. C includes a
space. The last element includes one space. Neither is split.

~~~
{C}
build
{R}/tests/desktop_image/replay
-o:none
-vet
-vet-nil-deref
-vet-uninitialized
-vet-atomic-access
-out:{B}
-export-dependencies:json
-export-dependencies-file:{G}
-show-system-calls
-extra-linker-flags:-v -Wl,-t,-dependency_info,{D}
~~~

Historical cwd R, HOME W/home, TMPDIR, TMP and TEMP W/tmp, PATH
/bin:/usr/bin, LC_ALL C, NO_COLOR 1 and XDG_{CONFIG,DATA,CACHE,STATE}_HOME
under HOME as config,data,cache,state respectively. The diagnostic uses
D beside tmp. Never relax check._build_slot or link_capture.capture_flags
to accommodate it. The planned build uses D **inside** slots/TARGET and
different output names. No historical request is a current Command.

## Private API and consumption

Keep in tests/desktop_image/replay/link_capture.py (already in BOUND_FILES)
with test_link_capture.py. If literal data moves to a separate private
Python module, bind it in BOUND_FILES in that change. Use frozen records,
exact bytes and tuples. T* means tuple[T, ...]. Case is a closed enum.

~~~
Case = P | L
Row = tuple[int, int, bytes]                  # tag offset, unsigned tag, payload
Line = (offset: int, raw: bytes)              # includes LF
Commands = (lines: Line*, driver: bytes*, ld: bytes*)
Load = (offset: int, path: Path, member: bytes | None)
Split = (commands: Commands, rows: Row*, loaded: Load*, stdout: bytes, dep: bytes)
_read_d(dep: bytes) -> Row*                   # L only
_read_commands(case: Case, argv: bytes*, stderr: bytes) -> Commands
_read_loads(stdout: bytes) -> Load*           # L only
_read_split(argv: bytes*, stderr: bytes, stdout: bytes, dep: bytes) -> Split
~~~

_read_split fixes L and checks all joins. P tests only _read_commands
with ld=() and an independently empty stdout. No optional absent-D branch
or fallback to P. Compare argv in full before reading printed commands.
Index bytes from zero, argv including program from zero, lines and record
ordinals below from one. Keep raw command lines and decoded vectors with
one element per argument, without display quotes or escapes. Loads index
stdout only. Preserve duplicate rows and offsets. Hold immutable inputs
through the synchronous call, accumulate locally, publish immutable values
once, raise inventory.Rejected on any mismatch without partial results.
No borrowed mutable views, retained state, I/O, environment, shell, shlex,
subprocess or decoding with replacement. No exception enables admission.

Use check.LOG_LIMIT (16 MiB, share the constant without a reverse import)
independently before scanning each stream, D and later the graph. Enforce
exact witness lengths up front and advance a bounded cursor against the
next expected literal, including each separator. No unbounded split on
hostile delimiters. Check remaining length before consuming. Require EOF
after the last expected byte. Hash matching alone cannot replace parsing.
Later the owner checks descriptor lengths before dispatch._intact with
data=True and private custody for child evidence, rechecks actual lengths
and preserves verify_dependencies. Reserve parse(cmd: Command, log: bytes,
dep: bytes) -> Trace and compare from the parent for reviewed merged
profiles only. Never synthesize merged offsets by concatenating streams.

## Exact stderr language

Each row below ends in one LF (0a). Empty rows are mandatory. Inside
these templates ~ denotes one SP (20), including leading and final SP.
Other than macro expansion there is no whitespace processing. Both start
with these five rows, including the empty fifth row.

~~~
[SYSTEM~CALL~OUTPUT]~xcrun~--sdk~macosx~--show-sdk-path~->~{K}

[SYSTEM~CALL]~ld-link
clang~-Wno-unused-command-line-argument~{DR}~~-o~"{B}"~~--sysroot~"{K}"~-L/usr/local/lib~-L/opt/homebrew/lib~~~~-framework~"Foundation"~-lm~~~-target~arm64-apple-macosx~~~{EX}~~-e~_main~-Wl,-rpath,@loader_path~~

~~~

EX is empty for P and exactly `-v~-Wl,-t,-dependency_info,{D}` for L.
P ends here. Only L continues with the following five rows.

~~~
Apple~clang~version~21.0.0~(clang-2100.5.3.3)
Target:~arm64-apple-macosx
Thread~model:~posix
InstalledDir:~{T}/bin
~"{T}/bin/ld"~-demangle~-lto_library~{T}/lib/libLTO.dylib~-dynamic~-arch~arm64~-platform_version~macos~27.0.0~27.3~-syslibroot~{K}~-mllvm~-enable-linkonceodr-outlining~-o~{B}~-L/usr/local/lib~-L/opt/homebrew/lib~{LD}~-framework~Foundation~-lm~-t~-dependency_info~{D}~-e~_main~-rpath~@loader_path~-lSystem~{A}
~~~

DR joins the 82 selected appendix suffixes prefixed individually with O,
each surrounded by double quotes, with exactly one SP between operands.
Dollar bytes remain literal. LD uses the same L vector and separator.
Only the eleven names containing $ are double quoted there, each $ printed
as backslash then $ (5c 24). All other LD operands are bare. Decode only
these exact forms by position. Preserve spelling in D and stdout with no
quotes or escapes. Check driver object indices 2..83 against ld 19..100
in sequence (count the two -L words individually). Reject any extra
invocation, banner, warning, response file, file list, option, shell syntax,
alternate quoting, tab, CR, NUL or missing LF. @loader_path is literal.
No merged interleaving is established, even between complete lines.

## Binary D and trace

D is exactly 460 records. Each has one tag octet, the specified nonempty
payload and one 00 terminator. Read the tag first even when zero. Require
the first terminator at exactly the expected end. Save the offset before
the tag and advance by payload length plus two. No padding or trailer.

| Ordinals | Hex tag | Exact ordered payloads |
|---|---|---|
| 1 | 00 | `@(#)PROGRAM:ld PROJECT:ld-27200` followed by one LF before NUL |
| 2..86 | 10 | 85 SDK reads below |
| 87 | 10 | A |
| 88..169 | 10 | all 82 O_L paths, unsigned bytewise ascending |
| 170..459 | 11 | all 290 distinct misses below, unsigned bytewise ascending |
| 460 | 40 | B_L alone, equal to driver -o, ld -o and request -out |

Record 2 starts at byte 34. EOF is 55997. Build expected order from
independent literals. Never sort the observed rows. Define U=K/usr/lib,
F=K/System/Library/Frameworks. Use these exact stub names.

~~~
CF={F}/CoreFoundation.framework/Versions/A/CoreFoundation.tbd
FN={F}/Foundation.framework/Foundation.tbd
SY={U}/libSystem.tbd
M={U}/libm.tbd
OB={U}/libobjc.A.tbd
~~~

Let S be the 39 literal stems in the following trace order. Each represents
U/system/STEM.tbd. For D use CF twice, FN once, SY once, M once, OB twice,
then the S paths in bytewise ascending order each twice adjacently.

~~~
libcache libcopyfile libkeymgr libmacho libquarantine libcommonCrypto libdyld
libcompiler_rt libremovefile libdispatch libsystem_blocks libsystem_collections
libsystem_asl libsystem_configuration libsystem_darwindirectory
libsystem_coreservices libsystem_darwin libsystem_dnssd libsystem_eligibility
libsystem_featureflags libsystem_networkextension libsystem_malloc libsystem_notify
libsystem_containermanager libcorecrypto libsystem_info libsystem_m
libsystem_pthread libsystem_secinit libsystem_sanitizers libsystem_platform
libsystem_symptoms libsystem_sandbox libsystem_trial libunwind libsystem_trace
libsystem_c libsystem_kernel libxpc
~~~

Expand the miss table exactly. A pair means append .dylib and .tbd
separately to each stem. Sort the combined **full paths** as above.

| Count | Literal expansion |
|---|---|
| 2 | concatenate K directly with A (A starts with /), and the same with final .a replaced by .tbd |
| 2 | CF and FN with final .tbd removed |
| 81 | U/ with pairs for S and .dylib alone for libSystem, libm, libobjc.A |
| 78 | U/swift/ with pairs for S |
| 39 | U/system/ with .dylib alone for S |
| 88 | /opt/homebrew/lib/ with pairs for S and libobjc.A, plus libSystem and libm each with .a, .dylib, .so and .tbd |

ldstdout has 411 LF-terminated nonempty lines. Each payload is the
specified path alone or A immediately followed by (MEMBER), literal ASCII
parentheses, no spaces. Use the appendix member list in order. Record
the line start and only the inner bytes for member, None for a plain path.

| Lines | Payloads |
|---|---|
| 1..82 | O_L plus the trace suffix vector below |
| 83..211 | members 1..129 |
| 212 | SY |
| 213..340 | members 130..257 |
| 341 | M |
| 342..369 | members 258..285 |
| 370 | FN |
| 371..377 | S entries 1..7 |
| 378 | OB |
| 379..409 | S entries 8..38 |
| 410 | CF |
| 411 | S entry 39 |

Join every distinct object by whole decoded path once each in driver,
ld, trace and D. Preserve both argv indices and both byte offsets.
Only independent enumeration differs here. For example builtin is operand
73, trace 82 and D record 91. Each of the 44 stub spellings occurs once
in trace and has the exact D multiplicity above. Consume both D occurrences
where required. Join all 285 members in position to the one A operand and
one D archive read. A bare archive trace line cannot replace a member.
No trace load for a miss, output, version or LTO option. Check D's location
in the request, -Wl word and -dependency_info argument separately from B.
Reject leftovers in either direction, even at equal total counts.

## What remains closed

* Before Path construction compare raw bytes, including every slash,
  against the complete spelling at its position. Require absolute paths
  with one leading slash, no empty, dot or dot-dot component, trailing
  slash, control, implicit decoding, case folding or normalization.
  No prefix, realpath, basename, symlink equivalent or shared target
  substitutes for a spelling. O is literal concatenation with a complete
  listed suffix. Neither token length nor temporary parent generalizes.
* The historical review-image-tool-and-archive.json reports 61 pins and
  45 external spellings for 44 files, with libm and libSystem sharing a
  target and versioned K versus MacOSX.sdk. These are leads only.
  The readers grant **no** physical alias. Later require an independent
  complete inventory of actual raw operands, exact approved hops (including
  readlink bytes and parent identities), final physical targets and pins.
  Enforce schema alias bounds 1..4096, unique canonical keys, no self
  mappings or key also a target, no missing, conflicting, chained-map or
  unused entries. Compare the whole approved map in both directions.
  Check actual filesystem hops separately with observe, including the
  cumulative 32-hop bound. Preserve both spellings for an independently
  reviewed shared target. Refuse unreviewed indirections, cycles, dangling
  or changed links, reused pin identities and multiple links. Keep strict
  single-link evidence and compiler rules. No shim exception here.
* The explicit -L sequence is /usr/local/lib then /opt/homebrew/lib.
  There is no /usr/local/lib miss in D. Neither sorting nor absence from
  D establishes search precedence or ENOENT. Require later independent
  inventory and review of explicit and implicit searches including roots,
  every candidate through each winner, framework and runtime choices,
  exact ordered librarySearch, all absent paths and physical inputs.
  Use no-follow first-missing-component evidence with the full suffix,
  including missing roots. Denial and ENOTDIR refuse. Keep the 4096
  path-list bounds and all schema conflicts. Unexplained defaults block.
* Preserve the sample-review restriction in review-image-link-capture.json.
  The synthetic lookup and recursive home/tmp changes at 330d03841
  establish no tool inventory. Before any real capture require separate
  review and authorization, pinned version/help and retention evidence,
  physical compiler version check, developer and SDK selection, shim and
  selected executable identities and link counts, actual library closure
  including dynamic loads, LTO, runtime archive and member inventory,
  SDK settings, system version and stable exclusive roots per parent.
  Neither the printed clang name nor an xcrun answer establishes execution.
  Keep unresolved selection or inventory open. No proposed discovery run.
* Every production key is absent. Require independent reviewed source
  keyed by complete tool pins and versions, mode and target, joined to
  revision, gitlink and policy. First none/replay needs authentic current
  merged child.log, D, exact Command, environment, zero outcome, graph,
  output and all before/after inventories including leftovers and retained
  object bytes from the same invocation. Compare with split evidence.
  Require a literal complete line schedule for each approved merge,
  preserving each channel order, with no arbitrary shuffle or broken line.
  Further require separate evidence of the same scope for none/desktopimageTests
  and none/replayTests and, only under release policy, speed/replay,
  speed/desktopimageTests and speed/replayTests. No reuse across targets,
  guessed test flags, second link or extra naming build. Keep the parent's
  one-build budget, ordering, deadlines and failure evidence rules.
* Before generalizing object positions require separate v2 review, source
  and compiler correspondence including builtin, COMPILER_MODULES authority,
  exact group counts (1..4096 total), layout bounds, occurrence joins
  and retained-file custody. Never pin these names for a new build.
  Preserve the parent's permitted independent object enumerations only,
  never reorder operands to match. Slice 3 still owns pre/post and closure
  comparisons, exclusive slot accounting, journal and publication.

## Mandatory offline tests and acceptance

1. Independently reconstruct both requests and stderr vectors and L's
   stdout and D. Assert file pins, exact decoded tokens, offsets, complete
   row and load vectors, round trips and joins. No oracle derived by the
   reader from the candidate. Exercise P separately and refuse it as L.
2. Reject every proper byte prefix of each nonempty channel independently
   with the other channels intact, including complete line and record
   boundaries. Reject every argv prefix, appended byte, extra terminator,
   appended complete event, duplicate command, CRLF, missing or extra LF,
   malformed version, unknown or moved tag, empty or unterminated payload,
   injected NUL, wrong output, extra output and swapped channels. Exercise
   zero, limit minus one, limit and limit plus one for the size guard.
   In-bound garbage still fails grammar. Keep graph and descriptor controls.
3. Mutate every fixed argument and separator in turn, including test/mode
   substitutions, flags split or joined, target, versions, SDK, selected
   ld, libLTO, search order, framework, entry, rpath, D and B. Exercise
   both dollar encodings, unquoted and overquoted words, @file, extra
   diagnostics, interleaved lines and partial writes. Reject coordinated
   edits across all channels too.
4. Keep the observed different object orders positive. Refuse permutations
   relative to each literal table, equal-count duplicate replacements,
   missing builtin per channel, changed parent, suffix or token, reordered
   ld operands, dropped repeated read, wrong stub alias, every missing
   candidate deletion, new miss, renamed, removed, duplicated or exchanged
   member and movement across either embedded stub. Mutate raw aliases
   before Path conversion. Retain separate later tests of physical hop,
   target, missing ancestor, hardlink, slot and closure changes and all
   parent admission controls. No pure test claims those observations.
5. Require independent review of literals against the pinned bytes and
   implementation review. Coordinator retains complete logs, final exits
   and commit for focused reader tests and replay Python discovery under
   both policies, including unchanged plan and refusal tests. No verification
   ran for this design. All existing formal, transcript, metadata, native,
   replay, mutation, safety, dependency, package, archive, bootstrap,
   browser, custody and final integration gates remain open. Parsing and
   equality introduce no state machine or exact algorithm. Only new
   retained control would need reviewed Quint invariants and replay, or
   a new exact algorithm a reviewed Lean theorem and proof before coding.

## Literal appendix

Whitespace separates complete suffixes or member names in these tables.
Line wrapping here has no wire meaning. No wildcard or inferred range.

### P driver

~~~
hash-crc32-16e51b8b0.o compress_filters-swap-16e525840.o
compress_lzma-common-16e5235c0.o compress_lzma-common$1-16e530070.o fmt-doc-16e513ff0.o
xxhash-16e527f10.o runtime-internal-16e50ee00.o strconv-deprecated-16e512eb0.o
archive-16e51fdb0.o os-16e5180a0.o compress_deflate-deflate$6-16e52f7d0.o
runtime-internal$1-16e52fc20.o utf16-16e517800.o archive_tar-common-16e520650.o
encoding_endian-16e521340.o mem-16e515130.o hash-adler32_arm64-16e51b460.o
runtime-error_checks-16e50e110.o compress_bzip2-common-16e521be0.o
compress_deflate-deflate$3-16e52eae0.o strconv-generic_float-16e513300.o
compress_filters-bcj2-16e524fa0.o runtime-default_temp_allocator_arena-16e50c730.o
runtime-internal_i128-16e50f250.o posix-16e51ce40.o
runtime-heap_allocator_unix-16e50e9b0.o slice-16e51db30.o
compress_deflate-deflate$1-16e52e240.o compress_deflate-deflate$5-16e52f380.o
compress_deflate-common-16e519a80.o fmt-fmt_os-16e514440.o unicode-inrange-16e515e20.o
runtime-core_builtin-16e50b5f0.o compress_xz-16e523e60.o crypto-16e520ef0.o
unix-16e51f510.o unicode-doc-16e5159d0.o compress_deflate-deflate$2-16e52e690.o
runtime-udivmod128-16e5121c0.o bufio-16e5166c0.o
runtime-dynamic_map_internal-16e50d870.o runtime-thread_management-16e511d70.o
runtime-os_specific_darwin-16e50faf0.o runtime-core-16e50b1a0.o
desktopimage-16e51c150.o compress_bzip2-compress-16e522030.o quint_odin-16e5191e0.o
io-16e516f60.o simd_arm-16e522d20.o runtime-heap_allocator-16e50e560.o
runtime-random_generator_chacha8_simd128-16e511920.o compress_lz4-16e5228d0.o
strconv_decimal-16e514890.o math-16e517c50.o compress_lzma-common$2-16e5304c0.o
main-16e512610.o sysinfo-16e524700.o compress-16e518d90.o
runtime-entry_unix-16e50dcc0.o runtime-os_specific-16e50f6a0.o
strconv-zmij$2-16e52ddf0.o runtime-random_generator_chacha8-16e511080.o
math_bits-16e514ce0.o strconv-zmij-16e513750.o hash-crc32_arm64-16e51bd00.o
strings-16e5173b0.o time-16e51abc0.o compress_deflate-deflate$4-16e52ef30.o
runtime-default_allocators_nil-16e50c2e0.o sha2-16e51a770.o strconv-zmij$1-16e52d9a0.o
libc-16e51df80.o builtin-16e5086b0.o reflect-16e5184f0.o
runtime-default_temporary_allocator-16e50cb80.o compress_filters-common-16e5253f0.o
runtime-print-16e50ff40.o utf8-16e516b10.o compress_lzma-lzip-16e523a10.o
bytes-16e518940.o compress_deflate-deflate-16e519ed0.o runtime-procs-16e510390.o

~~~

### L driver and ld

~~~
strconv-generic_float-12639a560.o strconv_decimal-12639c7e0.o
runtime-udivmod128-126399420.o runtime-dynamic_map_internal-126394ad0.o
libc-1263a5ed0.o math_bits-12639cc30.o compress_deflate-deflate$3-1263b5d40.o
compress_lzma-common$1-1263b6e80.o compress_xz-1263ab510.o slice-1263a4d90.o
runtime-os_specific-126396900.o strconv-deprecated-12639a110.o
compress_filters-common-1263ac650.o runtime-print-1263971a0.o
compress_deflate-deflate$6-1263b6a30.o mem-12639dd70.o
compress_deflate-common-1263a0440.o compress_deflate-deflate$2-1263b58f0.o
compress_filters-swap-1263acaa0.o unicode-doc-12639d4d0.o runtime-core-126392400.o
compress_lzma-common-1263aac70.o runtime-error_checks-126395370.o
compress_lzma-common$2-1263b72d0.o hash-crc32-1263a2b10.o
archive_tar-common-1263a8e40.o desktopimage-12639ae00.o unicode-inrange-12639d920.o
os-12639ea60.o compress_deflate-deflate$4-1263b6190.o encoding_endian-1263acef0.o
utf8-12639e610.o compress_bzip2-compress-1263a9f80.o unix-1263a7460.o
compress_bzip2-common-1263a9b30.o math-1263a78b0.o strconv-zmij-12639a9b0.o
archive-1263a85a0.o compress_lz4-1263aa3d0.o runtime-core_builtin-126392850.o
xxhash-1263b2dd0.o sha2-1263a19d0.o runtime-default_temp_allocator_arena-126393990.o
posix-1263a33b0.o bytes-12639f750.o compress_filters-bcj2-1263ac200.o
compress_deflate-deflate$5-1263b65e0.o runtime-procs-1263975f0.o main-126399870.o
hash-adler32_arm64-1263a26c0.o runtime-internal-126396060.o
runtime-os_specific_darwin-126396d50.o runtime-internal_i128-1263964b0.o
compress_deflate-deflate$1-1263b54a0.o strconv-zmij$2-1263b5050.o bufio-1263ad340.o
runtime-default_allocators_nil-126393540.o quint_odin-12639b250.o
compress_deflate-deflate-1263a0890.o
runtime-random_generator_chacha8_simd128-126398b80.o fmt-fmt_os-12639c390.o
runtime-internal$1-1263b7720.o compress-12639fba0.o hash-crc32_arm64-1263a2f60.o
runtime-random_generator_chacha8-1263982e0.o io-1263a1130.o
runtime-thread_management-126398fd0.o strings-12639eeb0.o strconv-zmij$1-1263b4c00.o
fmt-doc-12639bf40.o runtime-heap_allocator-1263957c0.o reflect-1263a8150.o
builtin-12638f910.o runtime-default_temporary_allocator-126393de0.o
runtime-entry_unix-126394f20.o compress_lzma-lzip-1263ab0c0.o sysinfo-1263b1840.o
time-1263a6bc0.o utf16-12639f300.o crypto-1263a5a80.o simd_arm-1263b13f0.o
runtime-heap_allocator_unix-126395c10.o

~~~

### L trace objects

~~~
libc-1263a5ed0.o strconv_decimal-12639c7e0.o math_bits-12639cc30.o
runtime-udivmod128-126399420.o slice-1263a4d90.o strconv-generic_float-12639a560.o
runtime-os_specific-126396900.o compress_deflate-deflate$3-1263b5d40.o
runtime-dynamic_map_internal-126394ad0.o compress_lzma-common$1-1263b6e80.o
strconv-deprecated-12639a110.o compress_xz-1263ab510.o
compress_deflate-deflate$6-1263b6a30.o runtime-print-1263971a0.o mem-12639dd70.o
compress_filters-common-1263ac650.o compress_filters-swap-1263acaa0.o
compress_deflate-common-1263a0440.o compress_deflate-deflate$2-1263b58f0.o
runtime-core-126392400.o unicode-doc-12639d4d0.o compress_lzma-common$2-1263b72d0.o
compress_lzma-common-1263aac70.o runtime-error_checks-126395370.o
hash-crc32-1263a2b10.o desktopimage-12639ae00.o unicode-inrange-12639d920.o
utf8-12639e610.o compress_deflate-deflate$4-1263b6190.o unix-1263a7460.o
encoding_endian-1263acef0.o compress_bzip2-common-1263a9b30.o
compress_bzip2-compress-1263a9f80.o os-12639ea60.o strconv-zmij-12639a9b0.o
compress_lz4-1263aa3d0.o archive_tar-common-1263a8e40.o sha2-1263a19d0.o
archive-1263a85a0.o xxhash-1263b2dd0.o posix-1263a33b0.o bytes-12639f750.o
runtime-core_builtin-126392850.o runtime-default_temp_allocator_arena-126393990.o
compress_filters-bcj2-1263ac200.o runtime-procs-1263975f0.o
hash-adler32_arm64-1263a26c0.o runtime-os_specific_darwin-126396d50.o
runtime-internal_i128-1263964b0.o compress_deflate-deflate$5-1263b65e0.o
runtime-internal-126396060.o bufio-1263ad340.o strconv-zmij$2-1263b5050.o
compress_deflate-deflate$1-1263b54a0.o runtime-default_allocators_nil-126393540.o
runtime-internal$1-1263b7720.o runtime-random_generator_chacha8_simd128-126398b80.o
fmt-fmt_os-12639c390.o main-126399870.o compress-12639fba0.o
compress_deflate-deflate-1263a0890.o quint_odin-12639b250.o
runtime-random_generator_chacha8-1263982e0.o hash-crc32_arm64-1263a2f60.o
io-1263a1130.o strings-12639eeb0.o runtime-thread_management-126398fd0.o
strconv-zmij$1-1263b4c00.o runtime-heap_allocator-1263957c0.o
runtime-entry_unix-126394f20.o runtime-default_temporary_allocator-126393de0.o
time-1263a6bc0.o sysinfo-1263b1840.o reflect-1263a8150.o utf16-12639f300.o
compress_lzma-lzip-1263ab0c0.o fmt-doc-12639bf40.o crypto-1263a5a80.o math-1263a78b0.o
simd_arm-1263b13f0.o runtime-heap_allocator_unix-126395c10.o builtin-12638f910.o

~~~

### L archive members

~~~
trunctfbf2.c.o truncsfbf2.c.o truncxfbf2.c.o truncdfbf2.c.o extendbfsf2.c.o
chkstk_darwin2.S.o chkstk_darwin.S.o outline_atomic_ldset8_5.S.o
outline_atomic_ldset8_4.S.o outline_atomic_ldset8_3.S.o outline_atomic_ldset8_2.S.o
outline_atomic_ldset8_1.S.o outline_atomic_ldset4_5.S.o outline_atomic_ldset4_4.S.o
outline_atomic_ldset4_3.S.o outline_atomic_ldset4_2.S.o outline_atomic_ldset4_1.S.o
outline_atomic_ldset2_5.S.o outline_atomic_ldset2_4.S.o outline_atomic_ldset2_3.S.o
outline_atomic_ldset2_2.S.o outline_atomic_ldset2_1.S.o outline_atomic_ldset1_5.S.o
outline_atomic_ldset1_4.S.o outline_atomic_ldset1_3.S.o outline_atomic_ldset1_2.S.o
outline_atomic_ldset1_1.S.o outline_atomic_ldeor8_5.S.o outline_atomic_ldeor8_4.S.o
outline_atomic_ldeor8_3.S.o outline_atomic_ldeor8_2.S.o outline_atomic_ldeor8_1.S.o
outline_atomic_ldeor4_5.S.o outline_atomic_ldeor4_4.S.o outline_atomic_ldeor4_3.S.o
outline_atomic_ldeor4_2.S.o outline_atomic_ldeor4_1.S.o outline_atomic_ldeor2_5.S.o
outline_atomic_ldeor2_4.S.o outline_atomic_ldeor2_3.S.o outline_atomic_ldeor2_2.S.o
outline_atomic_ldeor2_1.S.o outline_atomic_ldeor1_5.S.o outline_atomic_ldeor1_4.S.o
outline_atomic_ldeor1_3.S.o outline_atomic_ldeor1_2.S.o outline_atomic_ldeor1_1.S.o
outline_atomic_ldclr8_5.S.o outline_atomic_ldclr8_4.S.o outline_atomic_ldclr8_3.S.o
outline_atomic_ldclr8_2.S.o outline_atomic_ldclr8_1.S.o outline_atomic_ldclr4_5.S.o
outline_atomic_ldclr4_4.S.o outline_atomic_ldclr4_3.S.o outline_atomic_ldclr4_2.S.o
outline_atomic_ldclr4_1.S.o outline_atomic_ldclr2_5.S.o outline_atomic_ldclr2_4.S.o
outline_atomic_ldclr2_3.S.o outline_atomic_ldclr2_2.S.o outline_atomic_ldclr2_1.S.o
outline_atomic_ldclr1_5.S.o outline_atomic_ldclr1_4.S.o outline_atomic_ldclr1_3.S.o
outline_atomic_ldclr1_2.S.o outline_atomic_ldclr1_1.S.o outline_atomic_ldadd8_5.S.o
outline_atomic_ldadd8_4.S.o outline_atomic_ldadd8_3.S.o outline_atomic_ldadd8_2.S.o
outline_atomic_ldadd8_1.S.o outline_atomic_ldadd4_5.S.o outline_atomic_ldadd4_4.S.o
outline_atomic_ldadd4_3.S.o outline_atomic_ldadd4_2.S.o outline_atomic_ldadd4_1.S.o
outline_atomic_ldadd2_5.S.o outline_atomic_ldadd2_4.S.o outline_atomic_ldadd2_3.S.o
outline_atomic_ldadd2_2.S.o outline_atomic_ldadd2_1.S.o outline_atomic_ldadd1_5.S.o
outline_atomic_ldadd1_4.S.o outline_atomic_ldadd1_3.S.o outline_atomic_ldadd1_2.S.o
outline_atomic_ldadd1_1.S.o outline_atomic_swp8_5.S.o outline_atomic_swp8_4.S.o
outline_atomic_swp8_3.S.o outline_atomic_swp8_2.S.o outline_atomic_swp8_1.S.o
outline_atomic_swp4_5.S.o outline_atomic_swp4_4.S.o outline_atomic_swp4_3.S.o
outline_atomic_swp4_2.S.o outline_atomic_swp4_1.S.o outline_atomic_swp2_5.S.o
outline_atomic_swp2_4.S.o outline_atomic_swp2_3.S.o outline_atomic_swp2_2.S.o
outline_atomic_swp2_1.S.o outline_atomic_swp1_5.S.o outline_atomic_swp1_4.S.o
outline_atomic_swp1_3.S.o outline_atomic_swp1_2.S.o outline_atomic_swp1_1.S.o
outline_atomic_cas16_5.S.o outline_atomic_cas16_4.S.o outline_atomic_cas16_3.S.o
outline_atomic_cas16_2.S.o outline_atomic_cas16_1.S.o outline_atomic_cas8_5.S.o
outline_atomic_cas8_4.S.o outline_atomic_cas8_3.S.o outline_atomic_cas8_2.S.o
outline_atomic_cas8_1.S.o outline_atomic_cas4_5.S.o outline_atomic_cas4_4.S.o
outline_atomic_cas4_3.S.o outline_atomic_cas4_2.S.o outline_atomic_cas4_1.S.o
outline_atomic_cas2_5.S.o outline_atomic_cas2_4.S.o outline_atomic_cas2_3.S.o
outline_atomic_cas2_2.S.o outline_atomic_cas2_1.S.o outline_atomic_cas1_5.S.o
outline_atomic_cas1_4.S.o outline_atomic_cas1_3.S.o outline_atomic_cas1_2.S.o
outline_atomic_cas1_1.S.o arm_apple_sme_abi.s.o fp_mode.c.o emupac.cpp.o aarch64.c.o
clear_cache.c.o gcc_personality_v0.c.o atomic_thread_fence.c.o atomic_signal_fence.c.o
atomic_flag_test_and_set_explicit.c.o atomic_flag_test_and_set.c.o
atomic_flag_clear_explicit.c.o atomic_flag_clear.c.o eprintf.c.o
enable_execute_stack.c.o emutls.c.o umodti3.c.o umodsi3.c.o umoddi3.c.o udivti3.c.o
udivsi3.c.o udivmodti4.c.o udivmodsi4.c.o udivmoddi4.c.o udivdi3.c.o ucmpti2.c.o
ucmpdi2.c.o truncsfhf2.c.o truncdfsf2.c.o truncdfhf2.c.o subvti3.c.o subvsi3.c.o
subvdi3.c.o subsf3.c.o subdf3.c.o powisf2.c.o powidf2.c.o popcountti2.c.o
popcountsi2.c.o popcountdi2.c.o parityti2.c.o paritysi2.c.o paritydi2.c.o
os_version_check.c.o negvti2.c.o negvsi2.c.o negvdi2.c.o negti2.c.o negsf2.c.o
negdi2.c.o negdf2.c.o mulvti3.c.o mulvsi3.c.o mulvdi3.c.o multi3.c.o mulsf3.c.o
mulsc3.c.o muloti4.c.o mulosi4.c.o mulodi4.c.o muldi3.c.o muldf3.c.o muldc3.c.o
modti3.c.o modsi3.c.o moddi3.c.o lshrti3.c.o lshrdi3.c.o int_util.c.o floatuntisf.c.o
floatuntidf.c.o floatunsisf.c.o floatunsidf.c.o floatundisf.c.o floatundidf.c.o
floattisf.c.o floattidf.c.o floatsisf.c.o floatsidf.c.o floatdisf.c.o floatdidf.c.o
fixunssfti.c.o fixunssfsi.c.o fixunssfdi.c.o fixunsdfti.c.o fixunsdfsi.c.o
fixunsdfdi.c.o fixsfti.c.o fixsfsi.c.o fixsfdi.c.o fixdfti.c.o fixdfsi.c.o fixdfdi.c.o
ffsti2.c.o ffssi2.c.o ffsdi2.c.o extendhfdf2.c.o extendhfsf2.c.o extendsfdf2.c.o
divti3.c.o divsi3.c.o divsf3.c.o divsc3.c.o divmodti4.c.o divmodsi4.c.o divmoddi4.c.o
divdi3.c.o divdf3.c.o divdc3.c.o ctzti2.c.o ctzsi2.c.o ctzdi2.c.o comparesf2.c.o
comparedf2.c.o cmpti2.c.o cmpdi2.c.o clzti2.c.o clzsi2.c.o clzdi2.c.o bswapsi2.c.o
bswapdi2.c.o ashrti3.c.o ashrdi3.c.o ashlti3.c.o ashldi3.c.o addvti3.c.o addvsi3.c.o
addvdi3.c.o addsf3.c.o adddf3.c.o absvti2.c.o absvsi2.c.o absvdi2.c.o trunctfsf2.c.o
trunctfhf2.c.o trunctfdf2.c.o multc3.c.o floatuntitf.c.o floatunsitf.c.o
floatunditf.c.o floattitf.c.o floatsitf.c.o floatditf.c.o fixunstfti.c.o fixunstfsi.c.o
fixunstfdi.c.o fixtfti.c.o fixtfsi.c.o fixtfdi.c.o extendsftf2.c.o extendhftf2.c.o
extenddftf2.c.o divtc3.c.o comparetf2.c.o
~~~
