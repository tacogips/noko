# Darwin image child custody fixture

**Invariant.** One case may launch at most one pinned, locally built observer. Only the shared delivery child owns its two capture pipes, process group, stop decision and wait. Accept a case only after independent observations agree with its exact launch, bytes, terminal status, deadlines and teardown. A missing observation leaves the row open.

This is a test design for the child portion of [Step 5](../../docs/migration/desktop-image-tool-execution.md), independent of the engine and real tools. Preserve [delivery custody](../../docs/migration/desktopdelivery-process-custody.md). The existing image tests use inert bytes and a spawn double. The legacy child tests exercise a shell and descriptor maps. Neither supplies this evidence.

## Two proposed files under tests/desktop_image

* `child_custody/observer.c` is a tiny Darwin native executable using system C only. Fixed case table, no command interpreter, argument forwarding, exec, fork, external helper, user lookup, network, credential, UI or installation access. No configurable paths, sizes, signals, PIDs or delays. Unknown input exits 90.
* `child_custody/child_custody_darwin_test.odin` is a private `#+test`, `#+build darwin` deliverylocal overlay. Follow the isolated source staging precedent in tests/deskproof/transport/stage.py. The coordinator stages a byte-identical package and dependency closure with this single extra test file in the package, verifies source lists and hashes against the reviewed revision before and after, and selects only this test in a dedicated serial process. Never edit the checkout package or its imports. No new runner, production define, exported seam, validator or workflow change. If staging cannot preserve the actual sources and flags, leave execution open.

Use only core, system calls and the existing parent delivery types. The test owns its oracle, independent of production encoders, hash helpers, parsers and success predicates. Follow tests/desktop_image/check.py for independent expectations and the sibling native readiness pattern in tests/desktop_delivery/command/sibling. Do not import desktopimage into delivery. Keep the existing scripted image, real legacy, external reader and private custody tests intact.

## Admission and binding

Require a dedicated offline Darwin test environment with an unprivileged disposable identity, private local executable filesystem, known native ABI and loader, no user data, other group members, concurrent spawners, competing waiters, SIGCHLD auto-reap or ambient services accessible to the fixture. Require an already qualified independent run boundary that guarantees exclusive naming, group isolation, bounded teardown and collection of this exact run even on driver crash, failed wait or wedged syscall. Record that guarantee and its hard limit (at most 30 s per paired job) before admission. A shell timeout, process group alone or fixture alarm cannot provide it. No such facility is assumed present. Without it run no native case. Never add a watchdog process, privilege, process scan, tracing, interposition or cleanup by guessed identity.

Coordinator resolves the AGENTS.md build root before changing HOME, creates a fresh private run.XXXXXXXX there, sets TMPDIR/TMP/TEMP there and uses synthetic HOME and XDG roots. Keep verification binaries under a private per-run .raven output directory per repository rules. Use the physical absolute spelling throughout. Build the observer from the reviewed source alone with the pinned native compiler, warnings fatal, no instrumentation that changes startup descriptors. Install only this artifact as the single-link leaf `notarytool` under a dedicated private output directory with a space in its name. No search, system tool, symlink, wrapper or fallback. The coordinator binds that exact directory and independent artifact SHA-256 to the test build as fixed test-only inputs, never from ambient tool settings. This leaf and verb satisfy the existing path and action checks only.

Hold every edge no-follow from a trusted root. Check exact names, euid ownership of private nodes, no ACL, no aliases or writable outside access, stable named and held stats, device/inode, actual fd path and immutable binding through return. Require regular native 0500 file, size 1..8 MiB, read-only CLOEXEC fd, independent SHA-256 by bounded positional reads with exact EOF matching the build pin before, at final check and after. Reject any drift even with identical bytes. Create seven disjoint 0700 private directories home, config, data, state, cache, scratch and `work dir` under the run, held DIRECTORY/CLOEXEC. Keep paths canonical UTF-8 within 1023 bytes and all slots NUL-safe. No real developer root, approval or submission.

Private test surface (existing deliverylocal types, dd is the parent package) follows.

```odin
Case :: enum { Invalid, Inspect, Seven, Nineteen, Signal, OutCap, ErrCap,
               OutOver, ErrOver, Flood, OutFirst, ErrFirst, Hold,
               Cancel, PreCancel, Refuse }
exercise :: proc(t: ^testing.T, which: Case)
fixture_cancelled :: proc(data: rawptr) -> bool
current :: proc(data: rawptr, now: u64) -> dd.Error
final_check :: proc(data: rawptr, request: Image_Child_Request) -> dd.Error
observe :: proc(pid: posix.pid_t) -> (posix.pid_t, posix.Errno)
reap :: proc(pid: posix.pid_t) -> (posix.pid_t, i32, posix.Errno)
```

One address-stable case owner holds independent expected and request bytes, descriptor owners, fixed observation slots, clock samples and two distinct guarded arrays. Construct Image_Child_Request with tool .Notarytool, action .Submit, developer_root the held artifact parent, executable and pin {path, id, digest}, cwd the work directory, roots in the order above and exactly four words `[absolute_fixture_path, "submit", case_name, "two words *"]`. Case name is the exact enum spelling. No empty word, embedded NUL or extra slot. Supply the four times below. Call once, synchronously.

```odin
checks := Image_Child_Checks{data = &owner, cancelled = fixture_cancelled,
                            current = current, final_check = final_check}
result := run_image_child(request, checks, &owner.out.bytes, &owner.err.bytes)
```

The signature returns Image_Child_Result by value and borrows each `^[IMAGE_CHILD_STREAM_MAX]u8`. Assert 262144 independently. No access to either array during the call. No escaped borrows, moving owners, temporary backing, threads or asynchronous callbacks. Check allocation before use, keep allocator and full size through release, test each failure. Register partial cleanup at acquisition. Check widths before arithmetic or casts. Owner checks never assert, panic, start, signal or wait. current checks the local case permission then held identities, final_check compares every request field and byte to separate sealed inputs and repeats the binding checks. Refuse returns .Identity there. Neither grants release authority.

## Hook and FIFO matrix

Use file-private overlay declarations and a fresh thread-local borrow of the stable owner only for the synchronous recorder scope. Require a clean `child_test_hooks` on entry, save and restore the entire set and clear the borrow on every exit. The table lists every non-nil slot. The required Image_Child_Checks callbacks remain installed even in passive Inspect.

| Case or variant | child_test_hooks | Private FIFO | Driver action on first eligible EOF |
| --- | --- | --- | --- |
| Inspect (recorded), Seven, Nineteen, Signal | observe, reap | none | none |
| OutCap, ErrCap, OutOver, ErrOver, Flood | observe, reap | none | none |
| OutFirst, ErrFirst | observe, reap, close_reader | paired | release once |
| Hold (each limiting deadline), Cancel | observe, reap, close_reader | paired | latch readiness only |
| PreCancel, Refuse | observe, reap (require zero calls) | none | none |
| Inspect (additional passive run) | all nil | none | none |

Invalid is a rejected sentinel. Keep every unlisted hook nil throughout, including image_setup, image_spawn, image_destroy, invocation, image_close_writer, image_read, image_poll, image_clock, signal, tick and sleep. Enter only through run_image_child. Its unchanged path exercises image_child_encode, image_child_final, spawn_child with real del_spawn, drain_child_core and finish_child as reached. Never expose, copy or call file-private internals from the overlay.

For each observe or reap dispatch, save and temporarily clear just that slot, invoke the corresponding package-private observe_child or reap_child once with the unchanged custody selector, restore the slot and return the exact tuple. Record arguments and results without retries or errno changes. Only custody performs consuming waits. Mark finishing on entry to the **first** reap dispatch, including EINTR or failure. Keep checked attempt counts, first exact observation, mismatches and terminal tuple. For recorded launches require one consistent owned leader above 1, exact nonconsuming exit before normal reap and exactly one successful terminal wait matching result.status. Compare exit_observed to the observation history.

For all four paired cases create a fresh single-link 0600 FIFO named `gate` under held work before the call. Verify type, ownership, no ACL and named/held identity without following links. Preopen a nonblocking CLOEXEC reader then a nonblocking CLOEXEC keeper writer in the driver before its fd snapshot. Hold both through return. The driver never reads. No inherited map. Only after its startup audit and before closing the first stream, the child opens and checks its own nonblocking no-follow reader on that fixed leaf in the verified cwd. Require exclusive peers, stable binding and bounded polling. Missing pairing or uncertain attribution blocks the row.

The close_reader hook receives a descriptor pointer without a stream label. Snapshot its incoming value. The dispatcher close_reader is file-private and its real body delegates directly to package-private close_end. Forward **every** dispatch once to close_end with the original pointer, preserving invalidation and returning its exact error even on gate failure. This bypasses hook dispatch. Negative inputs are no-ops. Only the first live reader close with a successful return before finishing can trigger the table action. Latch a failed close and never substitute a later one. In the reviewed positive-PID path only read_capture on zero read closes a reader before finish_child. No reader closes inside finish_child, which enters reap before any abort drain or final closes. Exclude all those later calls even for live fds. Require this ordering and a valid launch for evidence. Attribute the first EOF by the audited child's sole closed writer while its peer stays open, corroborated by the exact stream contents, EOFs and terminal outcome. Never infer stream identity from fd numbering.

## Wire and observations

Start the driver with private null/pipe stdio, distinct poison values for all ten environment entries, an extra harmless marker, wrong cwd, blocked and ignored harmless signal (e.g. SIGUSR1), and private inheritable sentinel fds at 3..8 and a high slot (e.g. 127). Reserve only known vacant slots in an isolated process, never overwrite unknown descriptors. Include a CLOEXEC control. Use a finite host-guaranteed fd ceiling of at most 4096 with no preexisting higher fd. A lowered soft limit alone cannot establish this. Snapshot the driver's full open set, flags, identities, offsets where applicable and sentinel contents around each call and after fixture cleanup against the corresponding baseline.

Before opening anything, observer records argc, each argv byte string, terminator, raw environ vector through its terminator, getcwd, PID, PPID, group, signal mask and default disposition control, and every open descriptor by GETFD across the qualified range (only EBADF means absent). Require only 0,1,2, read-only null stdin matching /dev/null device and immediate EOF, distinct write-only pipe outputs with independently distinguishable bytes, empty mask, reset control, parent equal to driver, group equal to leader and distinct from driver group. Compare cwd path and dot identity to held work. Require exactly the four words and ten entries in encoder order, including multiplicity and empty PATH.

```text
HOME=<home>
XDG_CONFIG_HOME=<config>
XDG_DATA_HOME=<data>
XDG_STATE_HOME=<state>
XDG_CACHE_HOME=<cache>
TMPDIR=<scratch>
TMP=<scratch>
TEMP=<scratch>
LC_ALL=C
PATH=
```

Inspect, Seven, Nineteen and Signal send this report on stdout and the four literal stderr bytes ERR!. Use a fixed version byte, big-endian u32 counts and byte lengths, u64 identities and numeric facts, no native padding, at most 16 KiB total, four words and ten entries maximum. Reject malformed, duplicate, truncated, surplus or reordered data, missing terminators and unrepresentable fields. For payload cases keep the same startup checks locally and emit a fixed 24-byte prefix (three big-endian u64 values for PID, PPID and group) on the first active stream **inside** its budget. Treat all wire fields as untrusted data. Require representable PID > 1 distinct from the driver, PPID equal to the driver and PGID equal to PID and distinct from the driver group. For recorded launches also require agreement with the custody selector and exact reap. No wire value ever selects a syscall subject, including on mismatch. Never follow a reported path or operate on a reported descriptor. Independently compare every remaining byte by absolute stream offset (low byte of offset XOR 0x35 for stdout, 0xca for stderr). Unless otherwise specified require exit 0, primary and cleanup .None, exact EOF on both, no overflow or discard. Check exact counts, untouched poisoned tails and outer guards. No production decoding or textual trimming.

* Inspect, Seven and Nineteen exit 0, 7 and 19 after complete writes. Signal raises default unblocked SIGTERM on itself after writing. Require matching raw wait and WIFEXITED/WEXITSTATUS or WIFSIGNALED/WTERMSIG with exit_code -1. Nonzero and signal are terminal facts, both error channels still .None on clean drain.
* OutCap and ErrCap write exactly 262144 on the named stream, the other empty. Flood alternates bounded chunks to both, 262144 each, with both writers open. Require exact bytes, both EOFs, zero discard and no overflow. OutOver and ErrOver write exactly 262145 on one stream only, last byte separately. Require .Bounds, retained exact cap prefix, one discarded byte, only that overflow flag, empty peer, both EOFs and clean cleanup. Accept only independently matched exit 0 or racing custody SIGKILL with corresponding code. Never interpret overflow as complete output. Keep scripted simultaneous overflow controls since abort may prevent the second excess write.
* OutFirst and ErrFirst write 64 bytes including prefix on the named stream and close that writer. On the eligible EOF the driver writes exactly one byte (0x01) to its keeper writer once, nonblocking. Require a successful one-byte write and child receipt of that byte before the child closes its gate reader, writes 8192 bytes on the other stream and exits 0. Require both EOFs and clean exit. A missing or failed release fails the row.
* Hold and Cancel write exactly 24 prefix bytes on stdout, close stdout and retain stderr without data. The child waits on the gate with no release. Any byte fails. Require readiness latched before stop and before expiry. Cancel returns true at the first cancellation check after readiness. Hold stays uncancelled through the earlier absolute deadline, in separate runs with each deadline limiting. Require .Cancelled or .Timeout respectively, no prior leader exit, group then direct leader attempts, exact SIGKILL reap, -1, both EOFs and clean bounded discard with zero discarded bytes.
* PreCancel and Refuse require no attempt, no launch, no exact launch, no_spawn, zero times and counts, no wait or signal, .Cancelled or .Identity and clean cleanup.

For all launched rows require attempted and launched, exact_launch, !no_spawn, no lost custody, exact_reap, group_signalled, group_absent, last probe ESRCH, no wait error and cleanup .None. Check group success or ESRCH, EPERM only after observed exit, direct success or ESRCH only on abort without observed exit. Compare every flag and errno including absent attempts.

**Recorded launches only.** Require host exclusion of PID and PGID reuse through custody and independent postflight before admission. After return require uninterrupted ownership, consistent lineage, exact terminal reap and unambiguous private identity before any independent process probe. Use only the custody-recorded positive selector for exact-PID waitid (EXITED, NOWAIT, NOHANG) expecting ECHILD and its checked negation for the owned group zero probe expecting ESRCH. On missing, malformed or inconsistent reports, lost custody or any identity doubt, fail without probing or retargeting. Never use an external subject, destructive test signal, broad wait or process listing. Leave uncertain teardown to the qualified boundary.

**All-hooks-nil Inspect only.** Compare lineage solely for passive report consistency as above. Check the complete startup report, exact bytes, guards, Image_Child_Result including returned status and exit 0, clocks, bindings, fd snapshots, sentinels and cleanup. There is no independent selector, observation history or raw wait tuple. Perform no fixture waitid, waitpid, kill (including signal zero) or other process lookup, even on failure. Production custody still performs its own unchanged waits and group checks. This run cannot discharge recorded Inspect's independent reap and absence requirements.

Run each table case and variant twice total in the same serial driver with fresh resources. Require identical fd sets and unchanged sentinel bytes, names, metadata and flags. Keep child reports private.

## Time, cleanup and remaining evidence

Sample positive nondecreasing CLOCK_MONOTONIC_RAW ns independently before setup, at callbacks and after return. Set start_after to the initial sample and engine_clock to a fresh sample. Use checked addition for a 4 s fixture allowance clipped by a 6 s synthetic grant and a 5 s request from start_after. Swap the 4 and 5 s limits for the request-limited hold. Never restart a budget. Require max(start_after, engine_clock) <= started <= finished <= return sample, finished strictly below both limits on normal completion, and finished at or beyond the earlier limit for timeout. Require cancellation observed before expiry. Preserve cancellation, clock, current and final sample precedence, 4096-byte alternating reads, polls capped by 20 ms and remaining time, mandatory exact wait, separate strictly sub-5 s group probe budget and at most 64 abort drain rounds. Use existing scripted tests for internal order, EINTR, clock edges, loss, reuse and faults. Wall time alone cannot establish those calls.

Bound observer work independently by an 8 s self alarm with default action and unblocked delivery, finite nonblocking gate polls and bounded write loops with short I/O and EINTR handling. Fail closed on missing peer, unexpected byte, timeout or close failure. Keep parent callbacks bounded and nonblocking. On any discrepancy latch failure, allow custody to finish, then check all safely attributable postconditions before reporting assertions. Close each owned endpoint once, verify pins and remove only recorded private leaves and empty directories by held parent, check closes and restore hooks. Never free borrowed data early or change a returned result in defer. Uncertain wait, residue or teardown failure fails the run and invokes the prequalified external boundary, never a retry or abandoned child. Budget the two repetitions and all setup within the external limit or split into separate paired jobs.

**Descendant rows remain blocked in this precursor.** No fork mode. Darwin exact wait covers the direct child only. A waitable leader cannot reap a surviving descendant. EOF, a closed lifetime pipe and ESRCH cannot establish adoption and reap. No inherited gate fd is allowed. Require separately reviewed, already available isolated host ownership proving collection of every member on every failure before considering these rows. No assumption of a Linux subreaper on Darwin. Preserve the sibling requirements for same-group live descendants closing both writers before leader exit 0 and 19, trailing bytes released only after exact WNOWAIT exit, held writers through timeout and cancellation with exited and running leader, and independent termination, group absence and zombie-free collection. Require private ready, release and lifetime pipes, identity-bound lineage and bounded fail-safe evidence. No sleeps as proof. Single-leader EOF and hold tests cannot discharge these rows.

## Acceptance boundary

First exercise the oracle offline with fixed synthetic records and one-field corruptions of argv boundaries, environment, cwd, fd set, lineage, lengths, payload, EOF, status, clocks, sentinel and cleanup. Include synthetic negative-fd, failed-close and post-reap events, missing or extra gate actions and inconsistent lineage. Require zero proposed probe targets on identity failure and in passive Inspect. Require rejection at the intended comparison. Then require witnessed native rows on the qualified host. Kill single-guard mutants independently, including inherited fd, omitted argument, stream swap, cap off by one, early completion, wrong exit, deadline restart and missing finality check. Keep dangerous signal, wait and containment mutations strictly scripted. Never run a weakened isolation mutant against a real process. Record baseline, mutation identity and specific failing assertion. A crash, skipped case or timeout is no pass.

Coordinator retains exact revision, source and artifact bindings, host qualifications, flags, per-row results, complete private log paths and final exit statuses. Preserve vet, check modes, fatal bad memory, allocation failures, applicable sanitizers, safety, dependency and importer gates and final integration. Preserve the 62 effects, five-field rows, 107 directed and 1,000 seeded traces, exhaustive safe, six refutations, alias controls, independent current-consumer replay and all existing delivery, image, dry, journey and release gates. No production transition or new exact algorithm here. If new supervision or cleanup arbitration becomes necessary, stop for separate reviewed Quint design, simulation, exhaustive invariants, negative witnesses and independent replay. Require a reviewed Lean theorem and proof before a new exact algorithm.

Synthetic records establish only oracle behavior. Native evidence concerns only this fixture. Neither authorizes real tools, credentials, signing, mounting, release, activation or deployment. No implementation, host qualification or verification is claimed by this design.
