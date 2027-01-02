# Darwin voice helper cleanup and inventory release

Design for review against b3a41081556cb72e0e0ce1b00e2d5e1e68c36df1.
Both ordinary voice findings in gap-native-product91 are supported by source
inspection. Neither requires the standalone companion work. Implement only in
`odin/voice/helper_darwin.odin` and its `helper_darwin_test.odin`. Keep the
production file under 1,000 lines and its imports unchanged.

## Contract and evidence

The exact voice dispatch in `odin/cmd/noko/main.odin` passes through
`voice.process_main` in `host.odin` to `run_platform`. Preserve usage 2,
operational failure 1 and success 0. Apply the [lifecycle contract](noko-voice-input-lifecycle.md)
at lines 60–109 and 132–156. Each acquired descriptor gets one close attempt.
A failure consumes that ownership even when the OS outcome is ambiguous.
No successful verification or command may conceal a failed close. Retain
the first reason at each boundary. Always perform the remaining releases.

* **P1.** At helper lines 122–185 the identity escapes before two unchecked
  deferred closes. The rejection path in open_checked also drops a close
  result. Lines 283–352 discard parent pipe closes, including stderr EOF
  during pumping. Lines 585–595 return only the reap verdict. By then an
  early stderr close can already have cleared the ownership bit.
* **P2.** Lines 625–660 check a rendered inventory inside run_devices.
  Lines 801–816 discard the deadline value and still close and drain before
  emitting. Only an inventory still eligible at the first write may escape.
  Follow the ordering in `odin/connectors/apple/effects_darwin.odin:102–146`
  where a read stays private through cleanup. Keep voice's own signal and
  clock semantics. The two repairs can be reviewed independently.

## Private interfaces

Use package-private Odin declarations (`@(private)`). The following are
signatures and field additions. Keep existing callers valid via defaults.

```odin
Close_Site :: enum u8 { Digest, Binary, Out_Write, Err_Write, Out_Read, Err_Read }

// Add to Child_Ops, using its existing data pointer.
after_close: proc(data: rawptr, site: Close_Site, fd: c.int) -> bool,
emit: proc(data: rawptr, text: string) -> bool,

// Add to Process, separate from Ownership and child status.
close_failed: bool,

// Add to Deadline, borrowing its existing data pointer.
stop: proc(data: rawptr) -> bool,

close_fd :: proc(fd: ^c.int, site: Close_Site, ops: Child_Ops) -> bool
open_checked :: proc(path: ^Path, st: ^posix.stat_t, site: Close_Site, ops: Child_Ops) -> (fd: i32, reason: string)
check_digest :: proc(h: ^Helper, side_fd, fd: c.int) -> string
verify_helper :: proc(h: ^Helper, ops := Child_Ops{}) -> string
spawn_helper :: proc(h: ^Helper, argv: ^Argv, p: ^Process, ops := Child_Ops{}) -> string
run_helper :: proc(helper: ^Helper, req: Request, ops := Child_Ops{}) -> int
finish_devices :: proc(p: ^Process, deadline: Deadline) -> string
helper_status :: proc(p: ^Process, op: Operation, reason: string) -> int
```

Use the existing synchronous Child_Ops pattern. Production supplies zero
ops and a nil stop. The real close always runs. Save the fd, invalidate its
slot to -1, call c_close once, then call after_close if set even on error.
True from the probe injects failure. Return success only for real success
and no injection. Never retry, even for EINTR. Guard absent slots before
calling. Tests own all probe data in a stable frame through last use
(document the lifetime). No shared mutable hooks, environment switches,
new signal handling, threads, allocations for instrumentation or callbacks
retained beyond the call. Use test-file private recorders. In interrupted,
check the real cancellation flag or the optional local stop before expiry.
Use the latter only for new deterministic inventory tests. Leave existing
atomic signal tests intact.

## Verification and launch

1. Keep discovery order, refusal without fallback, path, lstat, permission,
   no-follow, fstat, execute, UTF-8, size, digest and pre-spawn identity
   checks unchanged. On rejected opened metadata, open_checked consumes
   its fd with close_fd and retains UNSAFE_HELPER even on close failure.
   Transfer only accepted descriptors. In verify_helper acquire digest
   then binary. Extract the existing access and bounded read/hash/token
   block to check_digest, which only borrows both fds and never sets id.
   Keep the candidate identity local. On every path after acquisition,
   explicitly close binary then digest if acquired, including digest alone
   on second-open failure. Record the first error, using
   `voice helper close failed` only on otherwise successful verification.
   Assign h.id once after both succeed. Return failure through the existing
   unavailable branch before argv or spawn. No deferred result mutation.
2. Initialize p with invalid readers and supplied ops in the existing reset.
   Until successful c_spawn the launch frame owns each created pipe.
   On second pipe failure close both first-pipe ends. On setup or spawn
   failure consume all four ends. Preserve `cannot start the voice helper`
   over rollback failures. Keep the existing scoped attribute and action
   destruction, descriptor collision refusal, argv storage, empty environment,
   signal defaults and group creation.
3. On spawn success immediately install pid, both readers and the current
   spawned/open bits in p, relinquishing the local reader slots. Attempt
   both parent writer closes in order even if the first fails. If either
   fails, record close_failed and **inside spawn_helper** call close_helper
   once before returning `voice helper shutdown failed`. Both callers
   already return 1 immediately on launch error. No read loop, capture
   flush, output, retry, second cleanup or unowned live child on that path.
   Keep stream and detector setup before capture launch and their existing
   scoped destruction on all returns.

## Shutdown and publication

Keep close_helper(^Process) -> bool and end_helper(^Process) -> bool
distinct. The latter continues to answer only the child question. Record
any reader failure monotonically in p.close_failed. This is a cleanup
diagnostic, never an input to release_plan, stop_flushes or leader decisions.
In close_stderr consume the open bit and fd even on failure, including
EOF and non-EINTR closure in drain_stderr_once during read, wait, teardown
or final drain. Check the live bit again when executing a previously
computed plan. A closed stream can still carry a failed close verdict.

Take the existing release_plan once per close_helper call. Consume planned
stdout and clear its bit, perform planned end_helper independently of all
close results, drain ready diagnostics within the current cap and close
remaining planned stderr. Combine saved reap success and absence of any
close failure only after all work. Never short-circuit a release. Repeated
cleanup after reap or loss issues no more closes, signals or collections
and retains failure. Preserve the existing bounded pending/EINTR handling,
unreaped leader observations, TERM exception, group and leader KILL order,
two independent 2 s windows, lost-child fence and single successful reap.
Loss or exhausted wait is failure, never a manufactured reap. Do not add a
retry loop or extend a window to recover a close error.

Keep the existing operation reason ahead of shutdown failure, including
malformed data, child failure and post-commit announcement errors. An early
diagnostic close failure belongs to shutdown even if discovered while
reading. It must neither convert a bad exit into cancellation nor alter a
clean capture flush. Pass ops.emit and ops.data to the existing Publisher
for capture tests. Keep unlimited streaming, the 2 s boundary exit wait,
Observed_First, cancellation before admission, single flush on admitted
cancellation or clean exit and discard on failure. Report shutdown failure
on otherwise successful capture. Never replay a sink, undo a committed WAV,
prune again or announce twice.

For devices bind `deadline := deadline_after(INVENTORY_BUDGET_MS)` once
at the existing successful spawn return in run_helper. Call finish_devices
with that value. It owns the whole old device branch from run_devices
through output and returns the reason to the existing reporting/status
branch. Extract the identical device and capture reporting tails as
helper_status. It returns 0 on empty reason, otherwise calls report_failure
and report_stderr and returns 1. Test the actual reason before passing it
to this same procedure. Keep all inner checks, Stop_First and the 10,000 ms absolute
monotonic limit. The inner procedure still deletes a rejected rendering.
On success transfer the nonempty exact string (even [] renders LF) to
finish_devices, which registers a single local delete with the same
allocator on every exit. The sink borrows only for its call.

Always call close_helper, preserve an earlier reason, otherwise map failed
cleanup to `voice helper shutdown failed`. Only on clean success call
interrupted(deadline) again immediately before the first emit. Cancelled
returns `cancelled`, Expired returns `voice device list timed out`, Data
calls ops.emit or the real emit_output once. No intervening drain, formatting
or reset. A refused write returns `writing the result failed`. Keep write_all
short-write and EINTR behavior. This is an admission check with no guarantee
of retracting bytes or bounding a write already started.

## Deterministic regression rows

`tests/voice/check.py:35,929–932` requires exactly 31 tests. Extend existing
@test bodies with unconditional calls to private table helpers. Keep every
old row and assertion. Use private temporary layouts and event-driven
fixtures only. Count close attempts by site and saved fd, verify real
closure immediately before reuse with closed, and count actual successful
collections separately from wait attempts. Record every emit attempt
including refusals. Fail on missing fault hits. Keep cleanup on test failure.

* Extend healthy_launches_get_the_exact_arguments. script_helper seeds id
  directly, bypassing verification. Use a fresh Helper with only its path
  and a fixed executable script with independently precomputed matching
  sidecar. Check real verify_helper success and identity, then real launch
  with an argv marker. For Binary, Digest and both injected failures expect
  one close each in reverse acquisition order, unchanged unpublished id,
  close reason, no launch marker, pipe activity or output. Exercise the
  same verify-before-run guard as discovery. Combine bad token with both
  faults and missing binary with digest fault. Require original mismatch
  or open reason and only acquired closes. Keep the native CLI slot tests.
* In the same launch table use real pipes and an offline child. Fail each
  writer and both, also combine with reader faults. Exercise both requests.
  Direct spawn_helper must return failed shutdown with both readers invalid,
  bits clear, one real reap and each of four sites once. Repeat cleanup and
  compare counters. Check run_helper returns 1 with zero emits and no WAV.
  Use an executable of invalid format to force actual spawn refusal with
  rollback close faults, four closes, no signal/reap and original start
  reason. Keep the existing lost-leader and group-member controls.
* Extend inventory_budget_holds_at_the_last_observation through
  finish_devices with real script output [] and timed collection. Use
  Deadline.now at 9999 with at = 10000. In Out_Read after_close (always
  after inner success on this path), record the reap count and change
  only the local clock/stop. Assert the last eligibility sample follows
  all close events on clean cleanup (stop can bypass the clock). On failed
  cleanup require no final eligibility sample. The sink must see released
  ownership. Require these
  rows through the production reason-to-status mapping.

  | Final ms | Stop | Cleanup | Sink | Reason | Status | Calls |
  | --- | --- | --- | --- | --- | --- | --- |
  | 9999 | no | clean | accept LF | empty | 0 | 1 |
  | 10000 or 10001 | no | clean | unused | voice device list timed out | 1 | 0 |
  | 9999 or 10000 | yes | clean | unused | cancelled | 1 | 0 |
  | 9999 | no | clean | refuse LF | writing the result failed | 1 | 1 |
  | 9999 or 10000 | either | failed | unused | voice helper shutdown failed | 1 | 0 |

  Repeat with a valid nonempty list and compare complete ordered bytes.
  Check one reap and exactly one free of the transferred rendering with
  size-aware tracking around the call (extend the Limited test pattern,
  require zero live and mismatched allocations). For failed cleanup inject
  Out_Read, Err_Read and both. Force early stderr EOF with a closed writer
  and explicit ready pump before reading. Separately hold a test-owned
  stderr writer open through final drain on a scripted already exiting
  child with scripted signal/collect, then close the test writer. Verify
  early failure survives cleared bits and final failure is caught even
  without EOF. Repeat close with unchanged counters. Combine invalid JSON
  and failed close plus late stop and require invalid-list reason. Also run
  actual run_helper with collecting ops for clean and failed cleanup.
* Extend a_failure_seen_before_cancellation_publishes_nothing using its
  header and 320 samples of 1000 with the 10 ms minimum. Keep real pipes,
  scripted observations and private inbox. Check unlimited Deadline{} with
  a clock beyond 10000 still permits data and existing cancellation rows.
  At clean EOF and admitted cancellation require one flush, sequence one,
  one announcement and one matching WAV. Inject final stdout or early
  stderr close failure and require the same committed bytes and counts
  with status 1. Exercise run_helper with the equivalent scripted helper,
  including clean status 0, failed close and refused announcement plus
  close failure (one attempt, one retained file, original publication
  error). Truncation or nonzero exit plus close fault still discards the
  pending tail, leaves prior files intact and preserves the operation error.
  No second publication on cleanup. Retain the real streaming CLI controls.

## Acceptance remains open

This is source analysis only. No verification ran. The coordinator owns
review, checked revision, private scratch, complete log paths and terminal
exits. Require package vetting and fatal bad-memory tests, safety, package
and importer checks, applicable sanitizers and check modes. Preserve
`verify:voice-input-lifecycle` in mise.toml including its dependencies,
native Darwin `tests/voice/check.py` and subsequent `tests/voice_capture/check.py`
with the checked CLI and storage pair. Keep consumer and private-import
controls, independent fixture and real CLI cases, staging inspection and
synthetic audio only. No live device, microphone, standalone, installation,
scheduling or validation changes. Default checks use -o:none and release
adds speed. Defer full default and release suites to final integration.
Missing or blocked gates remain open even if focused native rows pass.

`odin/voice/model.qnt` models logical spawn/release, stop, sink and frame
decisions. Its safe predicate and reap_run cover cleared bits and repeated
release, not syscall success or time at stdout. Preserve Ownership,
release_plan, all model inputs, 16 witnesses, safety sampling, 20 seeds,
current-consumer replay, flipped errOpen, frame and ring controls, all 11
mutants, Voice.lean and its positive and negative controls. No new process
transition or exact calculation is needed. If either becomes necessary,
isolate that extension for separate review before Odin work. Only a new
or changed machine requires its invariant, simulation, model check and
replay extension. Only a new or changed verified calculation requires a
new theorem and proof. Neither finding depends on such an extension.
