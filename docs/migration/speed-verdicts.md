# Reduce repeated announcement waits in verify:verdicts

Design base `7fff30c695603d70633813d55ecbfeac1e9ba495`. Change
`tests/adapters_test.py` and this document. Leave `tests/verdicts_test.py`,
shared libraries, products, fixtures, gates and runner unchanged.

## Reproduction and diagnosis

This is a cost defect in the check. No functional assertion failed.
The two supplied reports record 797 s (data, bc462a1c) and 806 s
(events, 0d09e77e) for the task, exit 0. The events report was still
unfinished when inspected. Both checkouts match this adapter file and
`tests/one_shot.py` byte for byte. Both differ in `tests/owned.py` and
`tests/verdicts_test.py` (including concurrent overflow handling and two
new controls). Their 44/87/87 runs are historical context only.

On the current source, a foreground scratch task used an unchanged copy
of `scripts/migration/run_checks.py` with the shared slots, private HOME,
Python 3.13.18 and this checkout's tests. The first scratch setup exited
1 before the runner because mise had no Python version. Pinning the
scratch task to the checkout interpreter resolved it. The scratch Git
commit 9f34137c identifies the probe workspace only. The full log records
the source HEAD and discovery counts. Task and runner exited 0, 71 s,
three tests OK in 70.892 s, no remaining child by waitpid.

`/Volumes/NVME 4TB/builds/raven/r1-speed-verdicts-5d4834d91c321ca8/checks.p_tjllnc/verify-profile.log`

| Focused unittest method | Wall seconds | Observed final waits |
| --- | ---: | --- |
| Transports.test_a_held_fixture_ends_with_the_owner_of_the_events_and_models_callers | 20.408 | Four held URLs across caller and release choices |
| Transports.test_the_work_detail_launcher_of_both_profiles | 10.241 | Two held URLs across profiles |
| Readiness.test_a_host_that_cannot_be_used_is_reaped_before_the_caller_goes_on | 40.242 | Two real 20 s deadlines, retained |

The profiler timed C calls to select inside `owned.read_line`, checking
the child PID with signal 0 at entry and return. After the complete
prefix, PID 32390 spent 4.809 s there, PID 32566 spent 4.993 s and PID
34842 spent 4.954 s. Complete lines with the same initial bytes continued
immediately. No evidence points to a redundant wait on a dead child.
`owned.py:233-239,386-397` already reuses a collected result.

At `tests/adapters_test.py:91-94,112-115,295-297` the synthetic host
flushes `http://127` without LF and holds stdout open for 120 s. Its EOF
twin writes the same bytes and exits. The caller selects five seconds
for the stall. `tests/one_shot.py:197-222` delegates to
`tests/owned.py:128-152`. The latter uses the same byte reader at
52-69 for each launch. After ten bytes, the only pending event is
expiry. The adapter matrices multiply this wait across unrelated
verdict and ownership decisions, then mise.toml:5490-5499 runs both
Python modes. The product and the failure classification are correct.

## Invariant and change

With a single absolute deadline D, a live writer, exactly the flushed
prefix consumed, no LF and no further byte or EOF ready, advancing the
reader's monotonic time to D yields the same NotReady, partial bytes and
ended=false as an empty select at D. Both branches share the raise at
`owned.py:61-62`. Only the reader's observation of time may change.
The child must still be owned, fed, read, terminated, drained and reaped
by the actual code. In particular, an exit before LF is a different
failure and cannot use this shortcut.

Add one test-only context manager near Adapter.mode. Enter it explicitly
for the table below, inside each subtest. For every mode except
`partial` use a no-op context. Keep all existing seconds patches and
arguments. Do not infer mode from bytes or install a suite-wide hook.

1. For the one synchronous partial launch, wrap `owned.read_line` with a
   forwarding function. Save and call the original once with the actual
   stream, arguments and limit. Require the supplied budget to equal
   5.0. Use unittest assertions that survive -O. Keep the wrapper outside
   any expected-exception catcher so a missed invocation cannot pass.
2. Only around that call, replace the **bindings** `owned.os` and
   `owned.time` with delegating proxies overriding read and monotonic.
   Never modify the shared modules. Forward other descriptors and
   threads unchanged. Record the first real monotonic sample as start.
   Keep real time and actual blocking select/read through the entire
   prefix. Observe bytes returned by real os.read on the target fd.
   Require an exact growing prefix, fail on EOF or mismatch. Once the
   tenth byte arrives, require a real zero-time readiness poll on that
   fd to be empty (any data or EOF fails). This poll observes state
   only. It never replaces the reader's select.
3. On the next clock query report at least start + 5.0, monotonically,
   and record the transition. Require the actual reader to raise
   owned.NotReady with the exact prefix, ended false and the original
   five-second diagnostic. Re-raise that same exception. Verify one
   targeted read_line and one expiry per selected launch, including
   paths that translate exceptions. Restore bindings in finally before
   `started` reaps the process (owned.py:110-120). Never supply an
   exception, verdict, readiness result, exit status or cleanup result.
   Preserve primary failures on unexpected paths.

| Apply only to partial rows at base lines in adapters_test.py | Launches per mode |
| --- | ---: |
| Callers.drive 348-362 and Owner 418-422 | 4 + 1 |
| Entries.broken 821-826 (835, 961, 997-998) and instance console 1047-1053 | 4 + 1 |
| Services.announcements 1667-1677 (1696, 1709, 1762, 1790, 1852) | 5 |
| Transports.drive 2125-2146 including both profiles at 2166-2170 | 5 |
| Events/models callers 2180-2196 and held fixtures 2223-2294 | 2 + 4 |
| Document loopback 2296-2314 and rerun/lineage 2497-2501, 2532-2539 | 1 + 2 |

This targets 29 repeated deadlines per mode, about 290 nominal seconds
across both runs before startup costs. This estimate is not a measured
saving. Leave real stalls in the second-start, collection and contention
cases (974, 1231, 1259, 1771, 1866, 2384), passkey, delegate and sender
controls (2719, 2803, 2930), every linger, retry, kill and grace path,
and the direct reader and announce tests at verdicts_test.py:627-631,
655-672. Preserve the private fixture timeout at 908-936 and concurrent
drain at 400-412. No sleep, tolerance, timeout, mutation or assertion
is removed. No new parallel work.

## Evidence required

* Repeat the first two focused methods sequentially in ordinary and
  optimized Python, twice each for stability. Use a private scratch
  task under the resolved odin_paths root, with the unmodified runner,
  pool and odin_paths script, the checkout tests linked as tests,
  a scratch Git source marker recording HEAD, and mise Python 3.13.18.
  Run `mise exec -- python -B scripts/migration/run_checks.py verify:profile --report "$TMPDIR/profile.json"`
  in that scratch copy. The temporary task runs a unittest.TestSuite of
  the named methods from adapters_test with tests on sys.path, via
  `python -B` and `python -B -O`. Time startTest through stopTest with
  real monotonic. For comparable tracing use sys.setprofile on
  c_call/c_return of select.select in the original read_line frame,
  logging monotonic, prefix, remaining budget and the announcing child's
  PID from the caller, checking liveness with os.kill(pid, 0).
  Keep full logs under .raven and record source, exits and timings.
* The performance regression is the six full final waits above.
  Before, all six occur. After, require four and two observed clock
  transitions respectively, no blocking select after the held prefix,
  and lower measured times. Do not add a flaky wall-time threshold.
  Compare test IDs, subtest parameters, child and collection counts,
  causes, lock release, teardown order and negative controls against
  the original source. Check waitpid(-1, WNOHANG) raises ChildProcessError
  after each isolated run, no surviving descendants or workers, and
  no descriptor growth. Treat any discrepancy or flake as open.
* On the sealed commit run the single complete gate
  `mise exec -- python -B scripts/migration/run_checks.py verify:verdicts`.
  Require runner and task exit 0 and a complete log with 46, 87 and
  87 tests OK in order, no skips, all existing mutation controls and
  both adapter modes intact. Record elapsed times and absolute log
  path. The focused probe is not acceptance evidence. No exploratory
  full run, Odin build or integration sweep is needed for this design.

## Implementation evidence

The focused probes used Python 3.13.18 and the checkout at
`cd343542c02c2b50c587bd7a08bb8d72ae394120` as the source marker. The baseline
ran the committed adapter. The second probe ran the working adapter with
SHA-256 `0ccf361bd418e7b680bd6365148b86f6114beb9e5518a2fa1ad84a9848d34ed0`.
Each repeat passed both tests. Times below are real wall seconds per method.

| Mode and repeat | Held fixture before | Held fixture after | Work detail before | Work detail after |
| --- | ---: | ---: | ---: | ---: |
| Ordinary 1 | 20.426 | 0.566 | 10.237 | 0.243 |
| Optimized 1 | 20.594 | 0.459 | 10.182 | 0.327 |
| Ordinary 2 | 20.498 | 0.615 | 10.267 | 0.291 |
| Optimized 2 | 20.542 | 0.545 | 10.204 | 0.314 |

Each baseline repeat observed four final blocking selects in the held-fixture
test and two in the work-detail test, with the child alive. Each updated
repeat observed four and two clock transitions respectively, with no blocking
select after a held prefix. The runner and task both exited 0 for each phase.
Task duration across the four repeats was 124 s before and 5 s after.

The test IDs, subtest parameters, launch and collection counts, and
announcement diagnostics and child exit statuses matched. After each method,
`waitpid(-1, WNOHANG)` raised `ChildProcessError`, all recorded child PIDs
were gone, and the thread and descriptor sets matched their starting values.
Discovery remained at 46 verdict and 87 adapter tests in both Python modes.
Removing the new helper, its import and the ten context entries yields the
original adapter AST, including the lock, teardown and negative controls.

Complete logs with exit evidence are under
`/Volumes/NVME 4TB/builds/raven/r1-speed-verdicts-5d4834d91c321ca8/completion/speed-verdicts/`.

| Evidence | Log | Exit |
| --- | --- | --- |
| Baseline | `checks.4z5botz9/verify-profile.log` | Task 0, runner 0 |
| Updated | `checks.h_1vf_rv/verify-profile.log` | Task 0, runner 0 |
| Coverage comparison | `comparison.log` | 0 |

The complete `verify:verdicts` run remains with the workflow gate on the
sealed implementation commit.
