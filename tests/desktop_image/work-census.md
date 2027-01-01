# W fixture runner startup on Darwin arm64

Design against `30d19eee36a17b27e1dd51b7da6a101759591d02`.
The [bounded descriptor contract](work-fixture.md#bounded-descriptor-operations)
requires two independent facts before the standalone runner can proceed.
The host can account for **every possible inherited descriptor**, and
the runner sees exactly the authorized seven with enough room to finish.
A quiet scan proves neither the host bound nor the origin of an open file.

This belongs only to the separately enabled [measurement entry](work-measure.md#separate-the-inputs-from-execution).
No guard in package initialization, inventory main, selector, seed, roots,
records, ordinary tests, delivery or production. No changes to measured
operations, callbacks, fault ordinals or fixture APIs. No new launcher,
peer, message, switch to bypass admission, validator or scheduling change.

## Admission outside the process

Follow [child custody](child-custody-fixture.md#wire-and-observations)
and [standard_fds](child_custody/observer.c). Before authorizing a positive
job the coordinator must have an independently reviewed guarantee tied to
this exact isolated run, executable, launch chain and descriptor map.

* Start from a trusted initial descriptor table with known origin and no
  slot >=4096. Document how the boundary established that fact. For example,
  a disposable environment created with only known low standard streams
  and a finite hard ceiling <=4096 from inception can supply a base case.
  Follow every inheritance, transfer, duplicate, remap and exec through
  the direct launcher, loader and runtime to the serial test entry. Account
  for temporary mapping sources, closures and CLOEXEC filtering. Establish
  that no step could introduce or retain a higher slot, including one
  predating a limit reduction. A chain starting at an arbitrary parent with
  today's small hard limit has no base case. Unknown history blocks the run.
* Require stable native limits through exit, no descriptor passing from
  outside, competing opens, closes, spawners, runtime workers changing the
  table, or other writers. Bind the evidence to the actual process lineage,
  private run, held identities and exact binary before launch and verify
  continuity through owned wait and cleanup. No self-asserted environment
  flag, PID lookup, fixture-supplied truth bit or scan can supply this proof.
  If the coordinator cannot establish it, leave admission open even if
  every local comparison would succeed.
* At the launch boundary and again in the runner use the actual Darwin
  `getrlimit(RLIMIT_NOFILE)` pair in native width. Reject query failure,
  infinity, zero, inverted limits, or hard >4096 before conversion, scan
  or fixture access. Require positive soft <= hard <=4096 and separately
  enough soft capacity below. Compare with the qualified pair, recheck at
  each census and reject drift. Never set, clamp, raise or lower either
  limit anywhere, including in a parent, subprocess or negative control.

**Supplied host facts.** Soft 8192 and hard 9223372036854775807
(Darwin infinity) fail before any descriptor search. SC_OPEN_MAX 8192,
kern.maxfilesperproc 122880 and launchctl maxfiles 256/unlimited do not
bound this lineage to 4096. A count, highest observed slot, clean low
prefix, larger scan, close sweep or a different default cannot qualify it.
Here no positive integrated census, admitted fixture cut, standalone W
case (including negative cases requiring that setup), or native child
fixture job requiring this ceiling can be credited. Do not launch them.
This says nothing adverse about independent inventory or ordinary tests.
The child fixture still has its own driver poisons, sentinels, observer
0..2, process containment, clocks, exact waits, group and descendant
obligations. Neither fixture qualifies the other. W starts no children.

## Exact standalone launch

Coordinator resolves the checkout build root before changing HOME. Use
one fresh physical 0700 `run.XXXXXXXX` R there per fixed case, umask 077,
private local filesystem, synthetic unprivileged owner, spaces in fixture
paths, private cwd R, no network, real HOME, services, credentials,
developer state or desktop. Reject presence of `NOKO_PACKAGING_DRY_RUN`
even empty **before** filtering the source environment. Launch only the
reviewed absolute, pinned test executable with the fixed single-test
selection in a serial process. No shell, search, wrapper, compiler,
payload or tool execution. Coordinator owns a finite outer watchdog,
bounded separate drains, exact wait, exit and teardown. Record actual
bounds before use. Require zero extra starts.

Construct the raw environment in this order, substituting the canonical
absolute R bytes. Create the five private subdirectories 0700. Verify
the complete vector again at entry through its null terminator, bounded
to ten entries plus end, exact keys, values, lengths and multiplicities.
No loader settings, inherited extras, duplicate keys or dispatch inputs.
Only the separately selected recording-decoy control replaces empty PATH
with its pinned private directory and requires zero starts. It cannot
supply the normal observation.

```text
HOME=R/home
XDG_CONFIG_HOME=R/config
XDG_DATA_HOME=R/data
XDG_STATE_HOME=R/state
XDG_CACHE_HOME=R/cache
TMPDIR=R
TMP=R
TEMP=R
LC_ALL=C
PATH=
```

Bind each slot to an independent coordinator expectation before mapping.
Use only known owned sources and vacant or reserved targets. Keep source
handles CLOEXEC, let only the seven mapped descriptions survive exec with
F_GETFD zero. The coordinator retains its own custody and compares the
actual runner observations to its held originals and mapping record.
Use existing private diagnostics and fixed reviewed layout, no input wire.
Do not derive expected identity solely from the fd being tested.

| FD | Required binding at entry |
|---|---|
| 0 | Read-only character device matching no-follow /dev/null by type, device, inode and rdev. Require immediate one-byte read EOF after identity check. |
| 1, 2 | Separate write-only anonymous pipe writers, FIFO, zero links, distinct identities, matched to stdout and stderr respectively. Coordinator owns the corresponding readers. |
| 3 | Read-only held manifest parent for literal `directed.tsv`. |
| 4 | Read-only held corpus parent for literal directory `directed`. |
| 5 | Read-only directory handle to the empty private euid-owned 0700 fixture root under R. |
| 6 | Read-only directory handle to the separate euid-owned 0700 seed directory of [five pinned files](work_measure_seed.py). |

Check F_GETFL access and exact stable status flags against the mapping,
fstat type and nonzero identity, applicable offsets without consuming
them, and for 3..6 canonical F_GETPATH and named/held route agreement.
Use separate descriptions for parents even when the two inventory leaves
have a common planned parent. Exclude unplanned aliases and overlapping
fixture, seed and input trees. Preserve inventory parent rules. Check
routes one at a time after headroom, no-follow from / with exact raw
spelling and reverse revalidation as in work-fixture. Keep selection
before opening fixture contents. Check empty root and exact seed listing
at their existing pre-use boundaries. Never scan through an inherited
directory stream, follow an untrusted reported path, or repair a mapping.

## Private test interface

Proposed `work_replay/measure_census_darwin_test.odin`, package main,
`#+test`, `#+build darwin`, `#+vet explicit-allocators`, private declarations.
Use core and existing package values. Only the separately enabled entry
calls the integration path. FD means posix.FD. These are local facts,
never a transferable admission token.

```text
CLimits = struct { soft, hard:u64 }
CSite = enum u8 { Invalid, Limit_Read, Limit_Range, Environment, Query,
                  Set, Binding, Capacity, Drift, Release, Complete }
CIssue = struct { site:CSite, fd:FD, errno:posix.Errno }
CSlot = struct { live:bool, fd_flags, status:i32, dev, ino, rdev:u64,
                 mode:u32, links:u64, offset:i64, has_offset:bool }
CTable = struct { slots:[4096]CSlot, count:int }
CAudit = struct { raw, limits:CLimits, expected, observed:CTable,
                  paths:[4]Measure_Root_Path, depth, required, peak:int,
                  first, recheck, cleanup:CIssue, ready:bool }
measure_census_limits(raw:^CLimits) -> (CLimits, CIssue)
measure_census_need(depth:int) -> (int, CIssue)
measure_census_scan(limits:CLimits, out:^CTable) -> CIssue
measure_census_start(audit:^CAudit, id:Case_ID) -> CIssue
measure_census_check(audit:^CAudit) -> CIssue
```

Only Complete with all required observations succeeds. Use fd -1 outside
a slot, capture raw errno immediately on failure. Limits reads the real
pair once, saves the native unsigned values in raw for diagnostics on
successful query and returns zero usable limits on rejection. Need is
pure checked sizing. Scan requires empty
scratch and publishes only a complete table. Start requires a fresh stable
owner and reviewed case, reads limits first, checks raw environment,
scans and checks the fixed map, computes capacity and verifies routes.
Set ready last. Check repeats limits and scan against the independent
expected live set from original bindings and actual acquisition journals.
Reject nil, alias, stale or reused output. No success injection or test
table accepted by start. Keep independent external qualification mandatory.

Scan **0 through 4095 inclusive** even if soft or hard is smaller.
Use F_GETFD at each number. Only -1 with EBADF denotes vacancy.
Any open unexpected slot including CLOEXEC or above soft fails. Any
other error fails after at most eight attempts total for retry-safe EINTR.
No allocating descriptors during enumeration. Capture live slot facts
without reads or writes, compare lseek(0, SEEK_CUR) where applicable,
explicitly distinguish nonseekable pipes. Require stable inherited offsets.
Compare mutable fields only under the existing explicit fixture deltas.
Retain full route, stamp, metadata and byte checks separately. No success
from equal counts, a repeated observation of a replacement, or an
incomplete scan.

### Capacity and lifetime

D counts nonempty components on the deepest legal absolute route the job
can traverse, including planned descendants, reopens, controls and unwind.
Derive from validated physical bases plus all fixed suffixes before
opening routes. Include the final component conservatively. If the full
set is not yet known budget the full legal maximum. With at most 1023
bytes, each component costs at least slash plus one byte, so D <=511.
Keep all existing UTF-8, 255-byte leaf, terminator and suffix checks.
Never shorten a route or impose a smaller depth bound.

| Live set | Total |
|---|---:|
| Inherited | 7 |
| Plus five seed files, twenty root children, reopened seed parent and dedicated workspace lock | 34 |
| Plus six creator directories | 40 |
| Plus five first-cut descriptions | 45 |
| Plus four observer roots and seventeen nodes before unlock | 66 |
| After checked workspace unlock only | 65 |

Intermediate cuts use actual prefixes in creation order. Serialize
scratch use. Reserve / and D edges, one fresh scan, one file, one
independent contention probe and one spare reopen. Thus peak budget
is `66 + (D + 1) + 4 = D + 71`, at most 582. At startup require exactly
seven occupied below soft and at least `D + 64` vacant below soft.
Check operands before addition, subtraction, indexing and narrowing.
Equality suffices. Reconcile actual occupancy and remaining simultaneous
needs at subsequent cuts. Selector duplicates, held manifest, directory,
trace and nested inventory rereads are transient in their own phase.
Account for them separately, release before provisioning and schedule
final inventory without overlapping scratch. Never charge a retained fd
twice or forget a still-live temporary. This bound covers fixture work,
not later engine or unrelated jobs.

Record high-water occupancy from acquisition and release accounting,
including internal temporaries, alongside the calculated bound. Boundary
scans alone cannot observe a transient peak. Reconcile unchanged helper
lifetimes from source and independent evidence, distinguish upper bounds
from observed peaks and leave missing evidence open. All new opens and
duplicates CLOEXEC. Track ownership immediately, including fdopendir
transfer on success only. Check the exact set after selection, each
fixture cut, unlock, final comparison, inventory recheck and each unwind
boundary. No inspection inserted inside measured callbacks.

The entry owns one zeroed audit allocation with explicit allocator until
last report, released at original size and address. Tables own no fds.
Keep diagnostics outside cleared storage. Borrow stdio. The entry owns
only the proven transferred 3..6, lending 3/4 to
`measure_select(MEASURE_DIRECTED, Inventory_Parents{3,4}, a, &selection)`
and 5/6 as `Handles{5,6}` to unchanged measure_prepare. Require both
inventory errors clear, matched, present and
`measure_plan_rows_match(selection, MEASURE_ALL_ROWS)`, plus a found
`measure_plan_case(fault)` for that exact case. Only prevalidated inventory_command consumes
its duplicates. Retain originals through the required post-run full
inventory and last borrower. Follow [fixture release](work-fixture.md#failure-and-release),
verify return to seven, close owned originals once in reverse order,
then verify only unchanged 0..2. Coordinator checks its own baseline too.

On any discrepancy including EMFILE, ENFILE, interrupted exhaustion,
allocation, close or free failure, invalidate readiness, stop forward
work, preserve first primary, recheck and cleanup independently in that
precedence and record every residual. Attempt only safe checks and owned
unwind. Clear ownership before terminal close, never retry ambiguous
effects or close strangers. Fence doubtful resources for isolated owner
teardown. No early return past cleanup, deferred result edits or partial
publication. An enabled missing or failed setup fails the job.

## Coordinator stages still due

1. Review and test pure bounds and independent synthetic snapshots.
   Include infinity, zero, inverted, 4096/4097, soft below hard, D=511,
   exact fit and one short, invalid depth, overflow, slot 7 and 4095,
   hidden high inheritance after historical lowering, broken lineage,
   non-EBADF, EINTR exhaustion, missing/swapped/aliased slots, flag,
   offset, identity, environment and cleanup drift. A synthetic high
   inheritance case must fail external qualification even with identical
   low scans. Kill individual guard mutations offline at the intended
   assertion. Never weaken a real launch.
2. On this host schedule only a dedicated **refusal** probe for the
   startup limit check in ordinary isolated tests. Exercise only the
   rejecting prefix of measure_census_start with a fresh audit and valid
   case after independently confirming the supplied limits still apply.
   Its first observation is measure_census_limits(&audit.raw). Retain the pair for
   diagnosis, expect Limit_Range, empty usable result, no readiness,
   zero scans, selection, fixture opens, writes, dispatch or starts.
   Demonstrate the stopped suffix independently. A changed host requires
   fresh qualification. A test asserting refusal may exit successfully.
   An enabled entry refusing must fail. Neither earns positive credit.
3. Independently run ordinary private component tests where supported.
   Follow measure_root_test_directory with fresh disjoint private
   directories under isolated TMPDIR, arbitrary owned CLOEXEC numbers,
   real pinned seeds for disk cuts and independent expected bytes.
   Use finite per-test acquisition budgets from the actual cut and route
   depth, checked local ownership and balance, bounded IO and watchdog.
   No assertion about unknown ambient slots. Test route, scan, metadata,
   read, creation and reverse removal, build cut, captures, seal, observer
   against separately hand-built trees, comparison and failure unwind
   in isolation. Keep independent literal vectors, substitution, lock,
   short IO, allocator and cleanup faults. Do not fake startup, call the
   enabled runner, dispatch W or treat component success as **any** gate
   credit. Existing tests retain their own inputs and expectations.
4. Only on an already qualified host stage the reviewed exact sources,
   artifact and pinned inputs. Check the real isolated startup and safe
   refusal controls separately, then the complete directed selector
   (1,062 entries, 16,469 rows, 5,880,113 bytes, index 292), real seed
   and root custody, successive fixture cuts and unwind, then joined
   prepare and each separately enabled planned case when its remaining
   dependencies are reviewed. Repeat full inventory as required. Preserve
   independent seeded inventory, all six cases, decoy and dry controls,
   [fixture acceptance](work-fixture.md#independent-acceptance-plan),
   [replay gates](work-replay.md#controls-and-acceptance), child custody,
   mutations, proofs, refutations, current replay and release obligations.
   No substitution for independent observation or final review.

Coordinator retains exact revision, host and lineage evidence, inputs,
flags, expected and actual facts, peak, cuts, failures, residuals, final
exit status and complete private log path per check. Keep scoped vet,
dependency and importer checks, check modes, fatal bad memory, safety,
applicable sanitizers and final integration. Missing evidence, incomplete
logs, skip, crash or timeout leave the gate open.

Straight-line validation and bounded accounting add no new machine or
exact algorithm. Only a genuinely new state machine requires a separately
reviewed Quint invariant, simulation, exhaustive checks, negative witnesses
and independent current replay. A genuinely new exact algorithm requires
a reviewed Lean theorem and proof before implementation. No implementation,
host qualification, execution or verification here. W accepted=false.
