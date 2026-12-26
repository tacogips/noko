# System audit of Darwin test fixtures

Design for p3audit-system. Every finding and line number below applies to clean HEAD
`6464b7eb7f679cdbd606b4e54cd6f1f2a7847a1f` (also the slice base).
All four are confirmed check defects. None needs a product, pin, proof, policy,
configuration or gate change. This resumes an existing draft. Neither review
report is present. Independent design and implementation reviews remain open.
Only this document changes at design time. Implementation is confined to the
three test files below. Extend existing cases in place, preserving all assertions
and counts, including the 17 adapter tests required by tests/terminal_control/check.py:26,129–133.

## SYS-R160 — stolen status and timeout

**Verdict and cause.** In `odin/tui/desk_darwin_test.odin:117–156` a failed
expectation at 141 records failure but continues. If the stolen row fails to
spawn, 148 can wait for PID 0 (a process group). The blocking steal precedes
the timer. The timeout return frees the view without retiring the process or
pipe. Product `desk_child_darwin.odin:107–110,150–181` publishes only a positive
PID, guards its nonblocking poll and closes on completion. The test bypasses
that guard. The reviewed contract in `noko-tui-topics.md:555–561,695,873–875`
requires a positive PID and reserves sent for confirmed successful exit.

**Change.** In that test file share private helpers with R174. Check both
view allocations before dereferencing. Install per-iteration cleanup after
the free defer and before any commit, so cleanup runs first on every exit.
Track a separate positive owned PID per slot, initially zero. Capture it
immediately on successful publication, before fallible assertions, including
an unexpected spawn on a refusal row. Require live and matching positive PID
before every fixture wait. Fail and return on missing expected publication.
Keep the existing Not_Started row separate.

Use one monotonic start and finite budget per row (keep the 30 s ceiling).
Steal with exact-PID waitpid(NOHANG), checking elapsed time even on EINTR.
Zero means pending, sleep at most a short poll interval. Only the exact PID
counts as a steal. Clear ownership immediately on consumption or ECHILD.
Unexpected loss fails the row. On intentional consumption leave the adapter
slot live for the existing desk_children poll to see ECHILD and report unknown.
No intervening spawn or other waiter. Preserve pending before and after quiet,
stale, action, diagnostic, sent and single-request assertions. Clear ownership
as soon as production retires each slot. Deadline expiry is failure, never
synthetic completion.

**Common cleanup.** These children have one synchronous waiter except for
the explicit steal. Never infer ownership from live alone. For each matching
owned slot first try waitpid with NOHANG. Exact PID discharges it, ECHILD
disowns without signaling, zero alone permits SIGKILL of that positive PID
under the single-waiter invariant. Retry interrupted probes under a separate
finite cleanup budget, rechecking ownership before another signal. After
signal (also ESRCH) poll to exact reap or ECHILD. Report unexpected loss,
other errors and cleanup exhaustion, continue cleaning siblings, never fall
back to a blocking or group wait. Use a fresh two-second cleanup budget per
owned slot. After a successful signal switch to reap-only polling. Treat
ESRCH as a reason to check status, never as proof of reap. Close any remaining live pipe once via
child_leave even when disowned. Never signal an invalid, consumed, mismatched
or lost slot. Do not use child_leave alone as a reap.

**Witness.** Extend an_answer_is_sent_only_when_its_child_ends_well using
the same guard and wait helpers. Drive a nonexistent program through the
stolen path with an expected refusal in the helper control, assert no wait or
signal attempt. Keep the real successful steal and assert unknown, closed pipe
and no cleanup signal. Force expiry on a confirmed running exec sleep child
with a zero test budget, then invoke the same cleanup and assert one targeted
kill, cleared slot, err = -1 and subsequent exact-PID NOHANG gives ECHILD.
Count calls at the helper boundary so a stale signal cannot pass unnoticed.
Before, the failed spawn exposes target 0 and timeout leaves a live child.
A dead child alone does not establish a reap.

## SYS-R174 — overlapping answers

**Verdict and cause.** `odin/tui/desk_darwin_test.odin:53–96` blocks in
waitid(EXITED, NOWAIT). NOWAIT preserves status but imposes no deadline.
The defer at 58–64 signals even after ECHILD and blocks in waitpid. The
adapter at `desk_darwin.odin:587–601` must consume both results itself in
one poll while retaining the peer. Reaping during observation would invalidate
the failure precedence test.

**Change and witness.** In a_failure_is_kept_over_a_later_success use the
same ownership and cleanup rules. Give the first two slots one shared budget
shorter than the peer lifetime (e.g. 10 s). Poll waitid(P_PID, exact ID,
EXITED | NOWAIT | NOHANG) with fresh zeroed siginfo each attempt. Only return
ready on success with si_pid equal to the target. Zero PID is pending.
Retry EINTR within budget, reject unexpected PID or errors. On ECHILD clear
ownership before returning failure. Preserve both success/failure permutations,
double failure, the three requests, exact text and all core slots. Verify peer
pending by nonconsuming probe, then reap it in cleanup. Keep the one real
desk_children call after observing both exits.

Exercise the observer against a running peer with a scripted clock that
expires after one real pending probe (assert one call and timeout), and
against a controlled already-reaped child with a still
live slot (ECHILD must disown, no signal, pipe closed). Use a synchronous
test-local injected EINTR before success and repeated interruptions through
expiry for both wait paths. Assert no renewed deadline. The old observer
could block until peer exit and the old defer would signal the stolen PID.
Removing NOWAIT must break the one-poll result, accepting a zero si_pid must
break the pending control. The two orders exchange which slot succeeds.
Neither assumes a scheduler order. Capture errno immediately after a negative
return. Keep injected results and call counts local to the row. A test shim
must intercept a forbidden target before issuing any syscall. The deadline
bounds fixture polling. It cannot preempt the internal EINTR loop of the
unchanged production child_poll at desk_child_darwin.odin:156–169.

## SYS-R155 — partial release archives

**Verdict and cause.** `odin/pluginexec/local/local_darwin_test.odin:986–1007`
ignores count and error on both headers, bodies, alignment and trailer.
A partial append can change length even on error. Failed single-byte padding
can leave the loop condition forever true. The returned slice loses capacity.
At 1039 the same defective generator feeds the signed digest, so comparing
only against another generated archive is circular. The archive verification
contract in `noko-legacy-plugin-exec-acquire.md:165–180` and safety guide
§§2–4 require complete bytes before hashing and a single allocation owner.

**Change.** In this file split out a fallible builder taking an explicit
allocator and returning an owned dynamic byte array plus success. Use a local
zero-capacity array with that allocator, release on every failure, return
nil/false and move the entire owner once on success. Use one checked block
append (nil error AND exact count), short-circuit both members. Replace the
padding loop by one zero slice of length (512 - len(content) % 512) % 512
and the trailer by one 1024-byte zero block. Keep header offsets, mode,
checksum spaces, NUL and ordering byte-identical. Bound sizes before arithmetic
and octal conversion, use fixed buffers for the 11 and 6 octal digits so
formatting cannot silently allocate or truncate. No retry of a partial write.

Keep release_archive's existing single-result signature as a required-fixture
wrapper over the builder with context.temp_allocator. Return a borrowed view
valid until the test arena resets, only after success. On failure stop the
fixture explicitly (unconditional test panic with static diagnostic, never
an optional assertion or empty archive). This guards the hash at 1039 and
all direct uses at 1122–23, 1297, 2124, 2143, 2169, 2179 and 2236 as well as
out-of-scope callers in launch_darwin_test.odin:424 and
acquire_recovery_darwin_test.odin:37–38 without changing them. Test expected
faults through the fallible builder, before the wrapper.

**Witness.** In every_listed_and_offered_manifest_is_released before switching
to temporary allocation, use Fail_At (786–808) backed by the tracked test
allocator. Count growth on success with at = -1, delete the owner, then refuse
each index in turn. Require one hit, zero later requests, nil result and
false, including a 513-byte manifest that leaves space for only one byte of
the second header on the baseline. Exercise checked writes with a prefilled
array with one spare byte and refused growth, and with no space. Check a
short count with nil error separately at the count predicate. Force faults
on header, content, nonempty pad and trailer via a test-local block writer
if growth does not reach each. Require no later writes or publication.
Keep the signed good/wrong release controls. Pin the independent HEAD result
for manifest `abc` and default script to 3072 bytes and SHA-256
`f27b6aadf505334f023c4bbb5493d8e00ef8e0ebeee0d102e49e9894b17f3d08`.
Check aligned and adjacent sizes (511/512/513), zero padding and trailer.
A changed byte or accepted partial write must fail even if signing and serving
would otherwise agree.

## SYS-R182 — linked record spelling

**Verdict and cause.** `odin/pluginexec/local/recover_darwin_test.odin:379–392`
escapes spaces only and substitutes raw path text into JSON. Reserved bytes,
literal percent and UTF-8 then fail canonical validation, and JSON quoting
can corrupt either the match or replacement. Registry values.odin:184–226
and document.odin:204–206,215–229 correctly require a valid external path
equal byte-for-byte to the decoded URI. Keep that refusal. Only a confirmed
enabled installation can advance recovery (noko-legacy-plugin-exec-acquire.md:196–210).

**Change and witness.** In foreign_record_cases keep both scopes and the
real outside tree. Use a leaf containing a space, literal %, #, ?, 雪, double
quote and backslash. spelled_record at 95–100 returns the inner object.
Reattach RECORDS_PREFIX and RECORDS_SUFFIX once with checked allocation
before decoding, or retain the complete original index from read_file.
Decode the original full one-record document, require
Ok, length one and the expected installed identity. Obtain reg.file_uri(outside,
context.temp_allocator) from lifecycle.odin:217–235 and check Ok. Keep this
arena alive through reconciliation. Set root_path, source = .Linked and
source_uri on that record and include .Root_Path, .Source_Kind and .Source_URI
in replaced. Use reg.encode (document.odin:314–350) for JSON quoting and
span preservation. Check status and use the full document exactly once,
without nesting wrappers. Keep disabled and original documents independent
of this mutation. For the disabled document change only Enabled on a fresh
decode and mark that field replaced. Verify disabled Installed on readback.
Use the untouched original bytes for the final row. Destroy decoded documents and release encoded arrays with
their owning allocator when no longer borrowed.

Decode again before writing. Assert enabled Linked, exact path and URI,
including the independently expected suffix escapes %20, %25, %23, %3F,
%E9%9B%AA, %22 and %5C. Keep a space-only positive control. Encode negative
copies changing only source_uri to raw # or ?, dangling %, lowercase escape,
escaped slash, escaped unreserved byte or another valid path. Require
Invalid_Document and never install those copies. Preserve the linked,
disabled, original sequence at 387–399. For each scope the first two keep
one intent with zero recovery reads and serial zero. Only the last advances
once, reads once, clears pending and records CUT_SERIAL (5). The old spelling
fails before recovery, so a decode failure is never evidence for kept.

## Reproduction and evidence

All paths starting with `.raven/` resolve here under
`/Volumes/NVME 4TB/builds/raven/r1-p3audit-system-34b538f86aaeca93/`.
Scratch probes used a private run from `root=$(python3 -B scripts/odin_paths.py)`,
`run=$(mktemp -d "$root/run.XXXXXXXX")`, TMPDIR/TMP/TEMP set to that run
and removed it on exit. The retained evidence consists of diagnostic logs.
The original draft records the following probe command. The disposable
probe source is no longer present.

```sh
mode=$(mise exec -- python -B -c 'from scripts import check_modes;print(check_modes.tool())')
mise exec -- env HOME="$run" odin test "$run/probe" -collection:repo="$PWD/odin" "$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$PWD/.raven/system-probe"
```

The scratch package used desk_child_darwin.odin with control_darwin.odin:33–64,98–101,
Fail_At and release_archive from the cited HEAD and the repository registry.
These are diagnostics on isolated paths. Exit 0 means the observation ran
to completion, including when the measured HEAD behavior was defective.

* `.raven/system-probe-1.log` exit 1 (scratch array iteration syntax),
  `.raven/system-probe-2.log` exit 0 (initial observation),
  `.raven/system-probe-3.log` exit 1 (incomplete scratch literal),
  `.raven/system-probe-4.log` exit 0 (corrected full-document probe).
* R160 and R174, probe 4. child_start on /nonexistent/noko-answer returned
  false, live false, PID zero. Intercepted the would-be wait argument.
  For /bin/sh -c 'exit 0', waitid with NOHANG and NOWAIT observed exit and
  exact waitpid still collected it. For 'exec /bin/sleep 5' the same observer
  was still pending at 100 ms. Killed and reaped that controlled child.
  Both subsequent observations gave ECHILD while live was still true, so the
  old defer condition was true. No stale signal or zero-PID wait was issued.
  The log does not print the final child_poll fields, signal count or
  cleanup result. Require explicit assertions for these in the adapter.
* R182, probe 4. Using pluginregistry_test.odin:8–22, changed the Linked
  path and URI first by the old substitution then via file_uri and encode.
  Space passed both. Percent, #, ?, 雪 and a quote/backslash pair each gave
  Invalid_Document before and Ok with exact decoded fields after.
* R155, probe 4. With abc, a one-shot refusal at zero-based allocations
  0, 1, 2 and 3 returned 2560, 2560, 2560 and 3071 bytes respectively,
  with 9, 2, 2 and 1 later allocation requests. The unfaulted control produced the
  golden digest above. `.raven/system-probe-5.log` exit 0 used 513 x bytes
  and persistent refusal from index 2. Instrumentation stopped the original
  padding loop at the first unchanged length to avoid hanging. Header two
  accepted 1 of 512 bytes, length and capacity both stayed 1537, and the
  original trailer continued requesting growth.
* R155, `.raven/system-probe-6.log` exit 0. A disposable variant checked
  block appends, deleted on failure and retained dynamic ownership on success.
  With tracked backing and fatal bad memory, all four abc and three 513-byte
  growth refusals returned nil with zero later requests, including short
  headers of 8 and 1 byte. Success preserved the abc digest and gave lengths
  3072 and 3584. This experiment did not implement the wrapper or change
  the checked-in tests.

* `.raven/system-probe-7.log` exit 0 repeated the tracked and child probes.
  The log confirms ECHILD with live still true in both cases. Suppression
  of the stale signal remains to be asserted. Seven changed URIs against /fx/a b (raw #, raw ?, dangling
  %, %3f, %2F, %61 and a different valid path) all returned Invalid_Document.
  These probes exercise the combined binding rule. In the implementation
  pair each malformed spelling with its intended decoded root where possible
  (e.g. %3f for ?, %61 for a and %2F for an internal separator) to isolate
  rejection of noncanonical escapes from ordinary path mismatch.

Run the assigned gates from the checkout, also on the final implementation
commit with a fresh report path. The runner assigns private homes, scratch
directories and machine-wide slots. Leave ODIN_CHECK_RELEASE unset. Keep
all dependency checks, proof runs, replay, mutation controls, headless PTYs,
loopback cases and fatal-memory tests.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/system-baseline.json verify:terminal-control verify:plugin-exec-acquire verify:safety
```

### Baseline status and limits

The inherited report `.raven/completion/system-baseline.json` covers the
revision above. It has `finished=false` and no runner exit. The invocation
is incomplete. Its completed tasks have individual final statuses and logs
under `.raven/checks.kvo1gb8d/`.

| Task | Exit | Complete log |
| --- | --- | --- |
| verify:packages | 0 | `.raven/checks.kvo1gb8d/builds.log` |
| verify:terminal-control | 0 | `.raven/checks.kvo1gb8d/verify-terminal-control.log` |
| verify:plugin-exec-acquire | 0 | `.raven/checks.kvo1gb8d/verify-plugin-exec-acquire.log` |

Terminal control reports 8 consumer and 17 adapter tests, 19 witnesses,
16 seeded traces, 5 rejected mutants and 16 PTY cases per mode. The plugin
log ends with the offline acquisition, stored record, launch refusal, scope
and refused release cases. These unchanged results do not exercise the new
faults. The missing safety task was requested separately at the same HEAD
with only this design untracked.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/system-safety.json verify:safety
```

The separate run finished with runner exit 0 and verify:safety exit 0.
The complete logs are `.raven/checks.jb0ebn06/builds.log` and
`.raven/checks.jb0ebn06/verify-safety.log` (46 tests successful).
Report `.raven/completion/system-safety.json` records dirty=true.

All four fixes were open at the end of the baseline. The isolated
probes did not establish the actual adapter timeout, EINTR and cleanup call
counts, every archive block refusal and wrapper behavior, or both recovery
scopes with the combined special-character leaf. Require those controls and
a finished three-task report on the implementation revision before acceptance.

## Implementation evidence

The design was approved at HEAD `98cdd506da08017d5b97ca190696def20fe9a404`
by `.raven/completion/design-review.json`. The implementation working tree
adds controls to the existing native tests. No earlier implementation review
or checks report was present when implementation started.

| ID | Verdict and exercised controls |
| --- | --- |
| SYS-R160 | Repaired in the Darwin adapter test. Refused spawn makes zero wait and signal attempts. The status thief waits for one exact child, retries an interruption, then leaves the adapter to report unknown and close its pipe. The running sleep child hits a zero budget, receives one targeted kill, and is reaped before a fresh exact wait confirms ECHILD. |
| SYS-R174 | Repaired in the same test. Bounded nonconsuming probes preserve both completion permutations and the double failure for one adapter poll. The peer remains pending across observation and is reaped in cleanup. An already-reaped child disowns its stale slot before cleanup, which closes the pipe with zero signal attempts. Scripted clock controls exhaust the original deadline across repeated interruptions for both wait paths. |
| SYS-R155 | Repaired in the release archive fixture. The builder refuses every tracked growth fault and all seven block faults, including successful short counts, without later writes or publishing bytes. The controls cover zero and one spare byte, 511/512/513-byte manifests, zero fill and the 3072-byte golden archive digest. The signed fixture still exercises both accepted and refused releases. |
| SYS-R182 | Repaired in the linked recovery fixture. Canonical encoding round-trips the combined leaf and a space-only leaf. Seven negative spellings fail decode against their intended roots. User and project recovery retain linked and disabled intents with zero reads and zero serial, then recover the original installed record with one read and serial 5. |

The focused commands ran with a private HOME and scratch directory, modes
from `scripts/check_modes.py`, and package-scoped nil, initialization and
atomic vetting. Both completed with exit 0 and fatal memory checks enabled.

| Package and selected cases | Complete log |
| --- | --- |
| `odin/tui` with `an_answer_is_sent_only_when_its_child_ends_well` | `.raven/system-focused-tui-8.log` |
| `odin/pluginexec/local` with `every_listed_and_offered_manifest_is_released,recovery_keeps_what_it_cannot_confirm` | `.raven/system-focused-local-8.log` |

The initial unscoped vet probe reported existing atomic-access errors in
dependency packages. The package-scoped probes use the same strict vet
flags with `-vet-packages:tui` and `-vet-packages:pluginexec_local` for the
changed packages. The initial logs are `.raven/system-focused-tui-2.log` and
`.raven/system-focused-local-2.log`, both exit 1. The native gates retain
their existing options.

Run from HEAD `98cdd506da08017d5b97ca190696def20fe9a404` with local
implementation changes and `ODIN_CHECK_RELEASE` unset.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/system-terminal.json verify:terminal-control
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/system-plugin.json verify:plugin-exec-acquire
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/system-implementation.json verify:terminal-control verify:plugin-exec-acquire verify:safety
```

The two individual runners finished with exit 0. Their shared package
checks also finished with exit 0.

| Individual check | Exit | Complete log | Shared build log |
| --- | --- | --- | --- |
| `verify:terminal-control` | 0 | `.raven/checks.mroee19c/verify-terminal-control.log` | `.raven/checks.mroee19c/builds.log` |
| `verify:plugin-exec-acquire` | 0 | `.raven/checks.29k1rcbf/verify-plugin-exec-acquire.log` | `.raven/checks.29k1rcbf/builds.log` |

The full slice runner finished with exit 0. The complete report is
`.raven/completion/system-implementation.json`. The three Odin diffs had
the same SHA-256 before and after verification.
`6a343ab21b610ab6cd68940e8cc95f3e899bfd01c46ef749551e8d2e957cb74d`

| Full slice check | Exit | Complete log |
| --- | --- | --- |
| `verify:terminal-control` | 0 | `.raven/checks.im1q75q8/verify-terminal-control.log` |
| `verify:plugin-exec-acquire` | 0 | `.raven/checks.im1q75q8/verify-plugin-exec-acquire.log` |
| `verify:safety` | 0 | `.raven/checks.im1q75q8/verify-safety.log` |
| `verify:packages` | 0 | `.raven/checks.im1q75q8/builds.log` |

Terminal control counted 8 consumer and 17 adapter tests, 19 witnesses,
16 seeded traces, five rejected mutants and 16 headless PTY cases. Plugin
acquisition passed 16 core, 51 local and four command tests, with the
offline CLI cases. Independent implementation review and verification of
the gate commit are pending in the completion workflow.
