# Wake supervisor log writers on release

Design for 12071de5801000a7d695dcb96b3fb52a2e8bf310. The appservice tree is
010d22b8f5367cd4a553c4a1288c5f8d90479f10 at this base, b9ae98de and the
earlier repair b7a75ab7. Keep the ENOENT repair in
[noko-p3-app-recovery](noko-p3-app-recovery.md). No dependency change.

## Diagnosis

This is a product scheduling defect. The [shell contract](noko-app-shell.md)
at lines 77, 229–240 and 837–839 requires a bounded wait, exclusive append
and 64 complete records for two ordinary supervisors. Keep the check.
In odin/appservice/appservice_test.odin:1186–1216 two independent opens start
16 Never services each. appservice.odin:230–277 attempts started and exited
before completion. The count at 1203 precedes the held-lock control. The
two short reads at 1208 and 1216 are consequences of the same omission.

* log_darwin.odin:76–82 uses a separate mutex per supervisor
  (appservice.odin:61). Every loser sleeps 5 ms even if the owner releases
  immediately. A burst of waiters can repeatedly miss free intervals.
  Unlock sends no notice to these sleepers. Expiry returns before open.
* At log_darwin.odin:95–110 the local winner holds that mutex while polling
  a second, shared file lock on the same original clock. A peer can release
  and reacquire between samples. Every missed release also stalls the local
  queue. On expiry with EAGAIN the descriptor closes without unlock or data
  IO. Both paths charge once at 39–42. Neither replays the event.
* A data close or unlock error after writing can charge a failure while
  leaving the line. In the reproduced losses no failing event reached a
  data write. The independent held probe at appservice_test.odin:1131–1159
  intentionally causes timeouts for name held. Exclude those only from
  diagnosis of the first wave. Keep every assertion.

The supplied historical log under
`$RAVEN_BUILD_ROOT/r1-p4audit-app-3c7028b727922e60/checks._qkp2eos/verify-app-shell.log`
shows 1/63/63 but has no syscall trace. Its precise failing branch is unknown.
The following are fresh focused probes, not acceptance runs.

## Evidence

Complete logs below are relative to this checkout's `.raven/completion/`.
Each row gives the final exit. Scratch copies used the local mise compiler,
check_modes.tool(), vet, fatal bad memory, one test runner thread, retained
executables beside the logs, private HOME and temp storage. The repeated
diagnostic extracted a trial from two_writers, kept both groups and the first
read, and ran the entire held tail on failures and every hundredth trial.
The permanent test must always run the entire tail. Timed rows alternate
fresh even trials and odd trials with private empty lock and log. Slow rows
give directory fd, name, event, mutex misses, cumulative time at mutex and
open, flock misses, cumulative time at acquisition and completion.

| Log | Exit | Observation |
| --- | --- | --- |
| trace.log | 1 | 500 fresh trials. Trials 482, 486, 491 and 496 lost 3, 2, 4 and 2 records respectively. Nine local timeouts and two flock EAGAIN expiries (250.608 and 250.145 ms). Both unheld closes succeeded. All 20 observed create ENOENTs recovered. |
| cold.log | 1 | Reduced probe failed to compile due to file-private fixture helpers. |
| cold2.log | 0 | With scratch helper visibility corrected, two barrier-synchronized threads on independent directory fds ran the current lock-open loop for 30,000 fresh lock names (unlink between joined rounds). 22,696 recovered opens, zero terminal failures. |
| timed.log | 0 | 160 trials. In warm trial 121 fd 4 s07 waited 108.389 ms locally and missed flock nine times before taking it at 153.714 ms and finishing at 153.916 ms. |
| single.log | 1 | Diagnostic trial helper lacked its final return. |
| single2.log | 0 | Corrected 300-trial run did not reproduce a loss. |
| delay.log | 1 | Diagnostic only, pause the first exclusive owner before write_line by 155 + 2 × trial ms. Cold trial 12 finished that event at 185.356 ms. s14 started missed the local mutex 47 times and expired at 253.765 ms. One failure and 63 on both reads. |
| fs.log | 0 | 60 trials timing native opens with errno preserved. No terminal open failure. |
| wake.log | 1 | Scratch release notifications with the same injected delay series. Trial 12 delivered all records. Trials 14, 20 and 23 still expired. In 23 one owner acquired at 236.727 ms and finished at 260.096 ms. |
| normalwake.log | 0 | Scratch notifications, 250 fresh and 250 warm ordinary trials, no losses. |

The scratch timing experiment supports removing idle polling gaps. It cannot
guarantee dispatch, filesystem progress or fairness within 250 ms. A writer
held past the deadline must still cause failure. Do not turn the delay sweep
into a required all-success test or infer the original machine's IO latency.

## Implementation boundary and invariant

Change only these files under odin/appservice. No changes to the harness,
proofs, controls, formats or configuration.

1. In appservice.odin beside log_mutex add a zero-initialized sync.Futex
   release counter in the stable supervisor. In log_darwin.odin add one
   private process-wide sync.Futex for file releases across supervisors.
   It carries no descriptor or ownership. Unrelated directories may wake
   each other but never serialize on a new global lock. No allocation,
   registration, thread, lifetime extension or constructor change.
2. In log_darwin.odin:76–110 snapshot the corresponding counter with
   sync.atomic_load_explicit (.Acquire) **before each try**. Keep
   mutex_try_lock and LOCK_EX | LOCK_NB as the only grants. Capture errno
   immediately. Only EAGAIN/EINTR may wait after failed flock. On a miss
   calculate remaining from the original start and limit. Fail at nonpositive
   remaining. Otherwise call sync.futex_wait_with_timeout on the sampled
   word with u32(sample) and min(RETRY, remaining). Never pass zero.
   Recheck the actual lock after a wake, mismatch, interruption or slice
   timeout, retaining the current try then test-on-miss deadline semantics.
   Never reset the clock. Keep 5 ms as the fallback for other processes
   and missed notifications, and 250/10 ms for normal/abort.
3. Use a private notify helper that atomically increments the word (.Release)
   and calls sync.futex_broadcast. After an acquired flock, finish write_line,
   attempt unlock then lock close exactly once, then notify file waiters
   even on reported release failure. No file notification from a failed
   acquisition. In the local defer unlock first, then notify local waiters
   on every local acquisition including open failure. Never publish a result
   through defer. Keep the actual write/unlock/close conjunction.
4. A release between sample and park changes the expected word so the wait
   cannot sleep on that stale value. A later release wakes parked contenders.
   Even counter wrap, unrelated wakes and failed releases grant no authority.
   Only one local holder can proceed, and only an exclusive file holder can
   call write_line once. Keep lines 84–95 and 155–253 intact, including
   flag and retry bounds, descriptor-relative opens, ownership, link, mode,
   inode and size checks, rotation, short-write handling and rollback.
   Preserve shutdown joins before descriptor or supervisor destruction.

## Deterministic detection

In appservice_test.odin extend refused_releases and its synchronous Faults
helpers (805–875, 944–1045). Keep the top-level test inventory. Provide
private optional wait instrumentation in log_darwin.odin via Log_Files,
defaulting to native behavior. Pass the counter pointer, pre-try sample
and bounded duration to the wait seam. Allow scripted elapsed time for
deadline tests. Use a private fixture file counter shared by both test
participants when checking exact increments, avoiding unrelated parallel
tests. Keep production defaults for ordinary tests. Borrow fixture state
only for the synchronous call.

* Force a local miss by preholding the mutex in the calling thread. In the
  first wait callback release via the production local release helper.
  Separately hold a real exclusive lock through another open and on the
  first file wait release via the production unlock/close/notify helper.
  At notification observe the corresponding mutex or independent flock is
  obtainable and release the probe immediately. Require the sampled word
  changed before parking, the native expected-value wait returns without
  timeout, no unconditional sleep, one successful retry, one exact started
  line, zero failures and balanced releases. Use bounded probes only.
* Model a free interval explicitly. In the wait adapter a changed word
  returns immediately. A blind sleep advances virtual time by RETRY and
  lets the rival reacquire and hold through expiry. In scratch route the
  old sleep through that adapter with no notification. Require the old
  local and flock paths separately to lose the event and charge one.
  Restore notifications and require the line in both cases. Also suppress
  each increment separately and check the stale-sample assertion fails.
  Preserve logs and require failure at the intended assertion.
* Hold through successive slice timeouts, inject a spurious wake while
  still held, and consume part of the budget locally before a file miss.
  Assert decreasing remaining time, capped final wait, no zero wait, no
  write or unowned unlock, one close if opened, one failure, then a successful
  native append after release. Cover both limits. Verify local notification
  on open refusal and file then local notification on failed releases.
  Keep all existing ENOENT, EINTR, EMFILE, release, rotation, allocation,
  contention, partial startup and stuck worker cases unchanged.
* Keep two_writers cold and unmodified. In scratch repeat its worker phase
  at least 500 times each fresh and warm, using distinct private directories
  and empty precreated 0600 files only for warm. Require zero failures,
  Whole, 64 parsed lines and exactly two started and two exited per name.
  Join both groups before teardown on every path. Run the full retained
  two_writers and refused_releases at least 30 times including the held
  tail and both 64 assertions. Report every failure, including timeouts.

## Verification after implementation

Resolve the build root with `mise exec -- python -B scripts/odin_paths.py`
before changing HOME. Inside mise use a private `mktemp -d "$root/run.XXXXXXXX"`
for HOME, TMPDIR, TMP and TEMP, clean only that run, keep distinct binaries
and complete logs under .raven. Leave ODIN_CHECK_RELEASE unset. Use offline
fixtures only. For focused probes inside that environment use

```sh
mode=$(PYTHONPATH=scripts python -B -c 'import check_modes; print(check_modes.tool())')
odin check odin/appservice -no-entry-point "$mode" -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access
odin test odin/appservice "$mode" -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_NAMES=appservice.two_writers,appservice.refused_releases -keep-executable -out:"$binary"
"$binary" -tests:appservice.two_writers,appservice.refused_releases
odin test "$scratch_package" "$mode" -debug -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access -sanitize:"$sanitizer" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$output"
```

Use the focused test command on each scratch control and stress variant
with its own output. Run the package separately with address and thread
sanitizers. For Darwin address only adapt the package declaration of
.agents/odin-safety/examples/asan_darwin.odin in scratch and set
ASAN_OPTIONS=detect_stack_use_after_return=1. Check link and execution.
Review the existing stack-borrow warnings at test lines 746 and 1154
against settle and the lifetime of each probe.

The verify step runs the sealed slice once from the checkout with inherited
recovery roots and private scratch per task.

```sh
mise exec -- python -B scripts/migration/run_checks.py verify:app-shell verify:safety verify:packages
```

Keep all shell proofs, runtime checks and mutation controls. Integration
owns --all. Record final exits and complete log paths. Timeout, incomplete
output or failed link leaves verification open. Implementation, final
verification and independent reviews remain pending.
