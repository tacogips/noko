# Noko parallel checks

Design for slice `noko-parallel-checks`, base 87ed07e. Test infrastructure only: nothing under `odin/` changes except `odin/runhost/check.py`, which is a check file. The repairs of `noko-suite-repair` stay as they are. `noko-cli-build-reuse.md` stays in force for builds, sealing and scripts. This document replaces only its rule that scripts run serially.

## 0. New base and check modes

The work was designed and measured on base 87ed07e. It now sits on 3f1178b, which adds the check modes of [noko-check-modes.md](noko-check-modes.md): `-o:none` by default, both modes only with `ODIN_CHECK_RELEASE=1`. The sections below describe the release run. In the default run:

- the matrix builds two masters (`production` and `driver`, `-o:none`), not four,
- `tests/runhost_native.py` runs one native suite, and `runhost/check.py` has no `native-speed`, `speed-build`, `speed-driver` or `cli-speed` group,
- `documentcli/check.py` builds three `noko` binaries, not four,
- the window plan has no optimized step. The builds started first are the two of the last mode that runs, so `-debug` in the default run.

Both forms take their modes from `scripts/check_modes.py`. T14 writes out both. `scripts/verify_check_modes.py` got one exemption, for `tests/parallel/check.py`, which writes command lists and compiles nothing, as the two other command-list tests do. T13's fake build takes 1.5 s: with 0.2 s the mutant M9 survived in the default run. With two workers both builds may still end together, so T13 also compares the jobs themselves.

## 1. Current gap

| Where | What happens today |
| --- | --- |
| `tests/cli_verification/matrix.py:139` `prebuild` | Four root builds, one after another. The two `-o:speed` builds take 235 to 598 s each. |
| `matrix.py:183` `run_serial` | Seven scripts, one after another. The loop returns at the first failure and does not name the tasks that never ran. |
| `matrix.py:168` `run_task` | `subprocess.run` in the caller's process group. SIGTERM ends `matrix.py` and leaves the script running. |
| `tests/window_verification/run.py:152` `execute` | 40 steps, one after another. |
| `odin/runhost/check.py:684` `main` | All native suites, builds and CLI suites, one after another. |
| `mise.toml:663` `test:runhost` | Native suite for `none`, then for `speed`, before `check.py` starts. |
| `tests/documentcli/check.py` | Four `noko` builds, one after another, in two places. |

### Where the time goes

All numbers come from earlier logs of the `noko-suite-repair` checkout. That machine was shared and its load was not recorded, except once: the history batch logged a load of 11.6. Per stage times of the last two rows come from creation and modification times of the stage logs.

| Task | Total | Large parts |
| --- | --- | --- |
| `verify:cli-matrix` | about 4,070 s (sum of builds and tasks, run a541d97; its last task failed after 152 s) | builds 491, model-switch 437, launch-profiles 1,643, run-wait 134, durable-routes 437, durable-plan 562, run-progress 215. plan-questions alone later took 892 s including its own builds |
| `verify:windows` | 2,877 s | `cli_check.py` 909, driver speed build 361, `fault_check.py` 315, speed build 264, runhost speed 228, counted units 182, model check 121, runhost none 101, window replay 97 |
| `test:runhost` | 1,990 s | two native suites 222 + 172, `check.py` 1,418. In `check.py`: speed build 361, native speed 277, cli-debug 185, native debug 171, cli-speed 130, alloc-failure 127 |
| `verify:document-operator` | 1,400 s | three speed builds 355 + 471 + 384, all other stages together about 190 |

## 2. Journey

An engineer runs `mise run verify:cli-matrix`. Up to two builds run together, then up to two scripts. The terminal shows `start` and result lines while they run and prints each script's complete output in one block when it ends. At the first failure the other scripts are stopped, the last lines list all seven tasks as passed, failed, stopped or not run, and the exit code is that of the failure. Ctrl-C ends every process of the run. `NOKO_CHECK_WORKERS=1` restores one at a time in the old order.

## 3. Invariants

The cap was 4 until REQ-app-08. The times measured below were taken with 4 workers.

- I1. At most `workers` jobs run at once, and `workers` is 1 to 2. `run_jobs` refuses another number; `Schedule` alone takes any.
- I2. With 1 worker, jobs start in plan order and never overlap.
- I3. A job starts only after everything it needs has passed (or ended, in keep-going mode).
- I4. After the first failure or a signal no job starts, except in keep-going mode after a failure.
- I5. Every job ends with exactly one outcome: passed, failed, stopped or not run.
- I6. The exit status is 0 only if every job passed and the masters are unchanged at the end. Otherwise it is the status of the first cause: the failed job's own status, or 128 + signal.
- I7. When the pool returns, no process of its jobs is alive. If one cannot be killed, the run fails and says so.
- I8. Output of two jobs is never mixed, and the whole output of each started job is printed, also after a failure or a stop.
- I9. Masters are mode 0555 in a 0500 directory while any task runs. Their stat snapshot is compared after every task and once at the end.
- I10. Commands, flags, seeds, modes, controls and assertions are the same as at the base.

## 4. Shared resources

Found by reading the seven scripts, every Python file they start, `vendor/raven/cli` (identical to `cli/`) and `lean-odin/audit_axioms.py`.

| Resource | Result |
| --- | --- |
| Ports, sockets | None. No script or its checks bind or listen. `quint verify`, the only Raven command that takes a port, is not used. |
| Raven run directory | `run_dir_posix.odin` creates `run.<16 hex>` with an exclusive `mkdirat`. |
| Quint traces and replay runners | `quint.odin` makes `traces.*` and `runner.*` with a temporary name. The fixed `.raven/replay` is used only when `RAVEN_RUNNER` is unset. Every script that replays sets it. |
| Lean objects, axiom audit | `.raven/olean/verify.*` and `.raven/audit/run.*`, both temporary names under a shared parent. |
| `.raven/run-progress-check`, `.raven/noko-window-replay`, `.raven/runhost` | Shared parents. Each run makes its own child with `mkdtemp`. |
| `raven builds prepare` | Every Raven call runs it. It only confirms existing links and accepts a concurrent identical prepare. |
| Lock files | `owner.lock` lives in each case's own store. |
| `.raven/...` in runstore and runhost native tests | Relative to a private fixture directory with its own `.raven`. |
| `/tmp` in native tests | Text for the argument parser and grants. Not written. |
| Compiler output | Next to `-out:`, which is private to each run. |
| `~/.quint/rust-evaluator-v0.8.0` | Read only once installed. A first installation could race, so the run must start with it present. `noko:raven` does not install it. See instruction 9. |
| Git | `git archive` and `git cat-file` only read. |
| Process table | `tests/durable_window/cli_common.py:331` searches `ps` for its own work directory, so it never sees another run. |
| Masters | Read by `cp` only. |

Probe during design (load average 52): two runs of `quint check` and `quint test` on the same model and two proofs of the same file ran together through four `raven builds run`. All exited 0 in 28 s and left nothing except the empty parents `audit` and `olean`. The full proof is the concurrent `verify:cli-matrix` run in section 11.

The history replay inside `launch_profiles.sh` picks one or two workers itself, two only when the one-minute load is at most half the CPUs (`scheduler.py:168`). So a matrix run can briefly have one extra process on an otherwise idle machine. Its script and its contract stay unchanged.

## 5. Stopping a whole task

Killing the task's process group is not enough. The checks start `noko` in new sessions (`tests/run_progress/check.py:211`, `tests/launch_profiles/check.py:90`, `tests/durable_routes/check.py:140`), and crash cases leave orphans whose parent is launchd.

A process belongs to a task if one of these holds:

1. its group is the task's group or a group already seen in the task,
2. an ancestor belongs to the task,
3. its command or environment in `/bin/ps -axEww` contains one of the task's private directories: its temp directory, or the run directory Raven gave it.

The Raven run directory is not known in advance. It is read from `RAVEN_RUN_DIR=` in the environment of a process that already matches. The value must be `<real .raven>/run.<16 hex>` and must differ from the caller's own run. It is only used to recognise processes. No file is ever removed by that name.

Design probe on this machine: with rules 1 and 2 alone, one orphan in its own session with a cleaned environment survived. With rule 3 none did. Rule 3 found the run directory of all four real Raven runs in 1.3 s. One `ps` call took 0.17 s with 861 processes. macOS hides the environment of system binaries such as `/bin/sh`, so all three rules are needed. The probes are in the notes, `design-probes/`.

Order: SIGINT to the task's own group, so that Python runs its `finally` blocks and the history scheduler removes its private stores. Then wait until no member is left, at most 40 s, which is above the scheduler's own 20 s + 10 s. Then SIGKILL to every member, repeated for at most 10 s. A second signal to the runner skips the wait. The runner never signals itself, its own group or its ancestors.

Limits: SIGKILL of the runner itself cannot be handled. After Ctrl-C the outer Raven process exits at once, so the prompt can return up to 50 s before the runner has finished cleaning. The runner must therefore survive a closed output. Files of a stopped task stay in `.raven` as evidence, as for any failed Raven run.

## 6. API

New file `tests/parallel/pool.py`, standard library only, no effect on import. It knows nothing about noko.

```python
WORKERS_VARIABLE = "NOKO_CHECK_WORKERS"
MAX_WORKERS = 2
GRACE = 40.0          # seconds from SIGINT to SIGKILL
KILL_WAIT = 10.0      # seconds until a survivor is reported
PASSED, FAILED, STOPPED, NOT_RUN = "passed", "failed", "stopped", "not run"

class Stopped(Exception): ...     # raised by call() in a job that is being stopped
class Survivors(Exception): ...   # a member outlived SIGKILL

def worker_count(env=os.environ, cpus=None) -> int
def exit_status(code) -> int      # negative return code -> 128 + signal

@dataclass(frozen=True)
class Job:
    name: str
    action: Callable[[], int]     # returns an exit status
    needs: tuple[str, ...] = ()
    first: bool = False           # start before others when workers > 1

class Schedule:                   # pure, no threads, no clock
    def __init__(self, jobs, workers, keep_going=False)
    def next(self) -> str | None  # a job that may start now; marks it running
    def finish(self, name, outcome, status=0)
    def stop(self, status)        # signal: nothing starts any more
    outcomes: dict[str, str]      # in plan order
    status: int
    done: bool

class Control:                    # one per run, a context manager
    def __init__(self, grace=GRACE)
    received: list[int]           # signals, oldest first
    stopping: threading.Event

@dataclass(frozen=True)
class Result:
    status: int
    outcomes: dict[str, str]

def run_jobs(jobs, workers, control, logs=None, emit=None, keep_going=False) -> Result
def call(argv, *, cwd=None, env=None, stdout=None, stderr=None, timeout=None, tokens=()) -> int
def say(text, end="\n")
```

- `worker_count`: unset or empty gives `max(1, min(2, cpus // 2))`, with `cpus` from `os.process_cpu_count()` (1 if unknown). Otherwise the value must be exactly `1` or `2`. Anything else exits with status 2 and a message that names the variable.
- `Schedule`: raises `ValueError` for duplicate names, unknown needs, cycles, or a second `finish`. `first` is ignored with 1 worker. With `keep_going` a failed need still releases its dependants, whose action decides.
- `Control`: on entry, in the main thread only, installs handlers for SIGINT, SIGTERM and SIGHUP that append to `received` and set `stopping`. Restores the old handlers on exit.
- `run_jobs`: with 1 worker it runs actions in the calling thread, and an exception from an action propagates after the job is marked failed. With more, each job has its own thread and an exception becomes status 1 with its traceback in the job's log. `Stopped` marks the job stopped. The main thread waits in steps of at most 0.1 s, so a signal acts promptly. It always joins every thread. On a stop it finally looks once more for processes whose environment names the caller's own `RAVEN_RUN_DIR`, except itself and its ancestors, and kills them.
- `logs`: a directory. Each job writes to `logs/<n>.log`. When a job ends, the main thread writes that file to stdout between a begin and an end line. Without `logs`, output goes where it went before.
- `emit`: receives the lines `start NAME`, `NAME OUTCOME status=N seconds=S leftover=K` and, at the end, `result NAME OUTCOME` for every job in plan order. An `OSError` while writing a line or a block is ignored after a stop and is a failure otherwise.
- `call`: inside a job it starts the process with `process_group=0` and stdin from `/dev/null`, sets `NOKO_CHECK_WORKERS=1` for it so that nested pools stay serial, writes to the job's log unless `stdout` is given, and polls. Launch errors (`OSError`) reach the caller, which maps them to 127 and 126 as before. It raises `Stopped` when `stopping` is set, after section 5 has run. It raises `subprocess.TimeoutExpired` after `timeout`, also after section 5. After a normal exit it kills what the task left behind and counts it as `leftover`. A leftover is reported, not a failure, because crash cases have always left a fake provider for up to 45 s. Outside a job it is `subprocess.run(...).returncode`.
- `say`: writes to the job's log inside a job, otherwise prints with flush.

Members of section 5 are computed by two functions that the tests call directly: `table()` and `members(rows, leader, groups, tokens, protected)`.

## 7. Use in the four gates

**`matrix.py`.** `execute` gets the signature

```python
execute(tasks, root, run_dir, builder=None, report=None, output=None,
        launcher=None, workers=None, journal=None)
```

- If `builder` or `launcher` is given, `workers` defaults to 1 and `journal` to nothing. That is how the existing 32 tests call it, so they stay unedited and still test the same path: `run_jobs` with one worker in the calling thread.
- Otherwise `workers` is `worker_count()` and `journal` is `report` with the prefix `cli-matrix: `. `main` keeps its three argument call.
- Logs go to `base/log`, and only when there is a journal. `test_runner_leaves_task_directories_to_raven` fixes the content of `base` without one.
- The default builder and launcher use `pool.call`. The launcher passes the task's temp directory as token and learns the Raven run.
- `prebuild` becomes one job per variant and mode, in first-use order. The body of its loop, with all its labels, becomes the action. Masters are sealed after all builds have passed. No script starts before that.
- `run_task` keeps its check: status 0 with a changed snapshot becomes `master-changed`, status 1. A failing task keeps its own status, and the journal gets `masters changed after NAME, also running: ...`.
- After the last task has ended, on every path, the snapshot is compared once more and the journal gets `masters unchanged` or `masters changed`. If all tasks passed and it changed, the run fails with `master-changed`.
- `release` runs after every process is gone.

**`run.py` of the window gates.** With 1 worker `Executor.execute` is unchanged. Otherwise each step is a job:

- needs: the producers of `step.needs`, and for a `reuse` step the step with the same `share`,
- `first`: `compile noko speed` and `compile noko driver-speed`,
- the default `launch` uses `pool.call`, with a temporary file where it captures. The two `print` calls that pass captured output on use `pool.say`,
- each job works on `copy.copy(self)`, which shares `built` and `shared`.

`plan.py` does not change. `quick` keeps two steps and also runs in the pool.

**`odin/runhost/check.py`.** Only the tail from `stage_alloc_failure()` on, in keep-going mode, because this check runs every stage and lists all failures. Groups in plan order:

| Job | Stages | Needs |
| --- | --- | --- |
| alloc | alloc-failure and its count note | |
| stores | runstore-native, flowrun-native | |
| debug | build-debug, driver-debug-build, cli-debug, flowrun-cli-debug | |
| speed-build | build-speed (`first`) | |
| speed-driver | driver-speed-build | |
| cli-speed | cli-speed | speed-build, speed-driver |

The conditions `if ok_debug and ok_driver_debug` and `if ok_speed and ok_driver_speed` stay. `stage` and `note` append to a list of the current thread, and `main` joins the lists in plan order, so the summary keeps its order. The earlier stages pass data to each other in `state` and stay serial.

**`test:runhost` in `mise.toml`.** The `for` loop moves to `tests/runhost_native.py`: two jobs, one per mode, each in a fresh fixture directory with an empty `.raven`. Each job builds one test binary and runs it, and the finished names must be the `@(test)` procedures of the sources less the three driver-only ones (`noko-p3-units`, which also owns the whole suite there: other tasks run only their groups through `tests/runhost_select.py`). The other lines stay. `mise.toml` calls it in place of the loop.

**`tests/documentcli/check.py`.** The four `noko` builds (`none`, `speed`, `grant_bypass`, `failure_exit_zero`) run in one pool just before the section "the shipped command". Same argument vectors, log names and 1,800 s limit. The controls are selected by defines and no source is edited, so building them earlier changes nothing. Their use stays where it is, in the same order. Steps are added to `summary["steps"]` in plan order.

### Not made parallel

| Part | Reason |
| --- | --- |
| Inside `launch_profiles.sh` (about 1,600 s) | Steps share one work directory and the script is under the build reuse contract. It is now the lower limit of the matrix. |
| Inside `cli_check.py` (909 s) | Cases share one failure counter, a final survivor check and spawned process lists. It is the lower limit of `verify:windows`. |
| Front of `runhost/check.py`, all replay and mutation stages | Each uses the traces or binary of the one before. |
| Rest of `documentcli/check.py` | About 190 s of short stages. Controls must run between clean passes. |
| `verify:workflow-http`, `verify:research-threads` | Not measured inside. Left for a later slice. |
| Several tasks under `mise run --jobs N` | Each has its own limit. Use `--jobs 1`, or set `NOKO_CHECK_WORKERS` so that the product is at most 2. |

## 8. Real time

Product contract: `--deadline-ms` is a fixed budget from the start of the run, and at its end the run is `timeout` with exit 124. Tests choose the number. Four places need the product to reach a point before a short deadline, so load can break them:

| Place | Deadline | Must happen first |
| --- | --- | --- |
| `odin/runhost/tests/check.py:596` | 4,000 ms | the gated agent starts |
| `odin/runhost/tests/check.py:727` | 3,000 ms | the child that ignores SIGTERM starts |
| `odin/runhost/tests/durable_plan_check.py:502` | 1,500 ms, then `sleep(2.0)` | the driver reaches the crash cut |
| `tests/launch_profiles/history_check.py:235` | 1,500 ms, then `sleep(2.0)` | one launch, then the crash cut |

`tests/durable_window/cli_check.py:468` also uses 1,500 ms but accepts a deadline before the first start. `tests/run_progress/check.py` uses stall times of 2 and 3 s against providers that hang longer, and an upper bound of 25 s at line 352.

Do not widen anything in advance. Collect evidence first (instruction 8). If one of the four fails under load and its log shows that the deadline came first, raise that deadline to 10,000 ms and the following sleep to the deadline plus 0.5 s, and record the failing log. The expected result (`timeout`, 124, launch counts) must not change. Any other timing failure is reported, not edited.

## 9. Files

| File | Change |
| --- | --- |
| `tests/parallel/pool.py` | new |
| `tests/parallel/check.py` | new, section 10 |
| `tests/runhost_native.py` | new |
| `tests/cli_verification/matrix.py` | section 7 |
| `tests/window_verification/run.py` | section 7 |
| `odin/runhost/check.py` | section 7 |
| `tests/documentcli/check.py` | section 7 |
| `mise.toml` | new task, `[tasks.test]` entry, loop in `test:runhost`, descriptions of `verify:cli-matrix` |
| `docs/migration/noko-cli-build-reuse.md` | one line that points here for scheduling |
| the four files of section 8 | only under the rule given there |
| `scripts/verify_check_modes.py` | one exemption for `tests/parallel/check.py`, see section 0 |
| `tests/launch_profiles/sources.py` | `build` adds the default mode only when the caller names no `-o` flag (see below) |

`sources.py` repairs a defect of base 3f1178b that the first default-mode matrix run found: `build` added `-o:none` and `history_check.py` passed `-o:{mode}` too, and odin refuses a second `-o`. `test:launch-profiles` could not pass in the default run.

No `.odin` file changes, by the scope of the slice. It is a maintenance slice, like `noko-suite-repair` and `noko-check-modes`. A gate rule that asks for a production Odin change does not apply to it, and no Odin edit may be made to satisfy that rule.

The seven `.sh` files, `plan.py`, both existing `check.py` files of the matrix and window gates, `vendor/` and the rest of `scripts/` do not change. `tests/parallel/check.py` must not contain the text `noko_artifact.py` or `noko_artifact.command(`, and `documentcli/check.py` must keep it, because `tests/noko_artifact/check.py:599` counts files by that text.

**Lean and Quint: none.** The only arithmetic is a clamp to 1 to 2. The scheduler is a small state machine, but it is Python, and Raven replays bind Quint models to Odin code. A model without replay would prove nothing about this code. Instead `Schedule` is pure, and the check walks every reachable state of small plans (T1).

**Gekko gaps:** none. No user interface or low-level code is touched. No duplication between Emaki and Bukko is involved.

## 10. Acceptance: `tests/parallel/check.py`

`unittest`, no compiler, offline, target below 90 s. Expected values are written in the test or computed by the test from event files. They are never read from `pool`. `--against DIR` puts `DIR` first on the import path and runs the named tests against the modules there.

| Test | Expectation and where it comes from |
| --- | --- |
| T1 `schedule_every_interleaving` | Walk all event orders for up to 4 jobs, 1 to 3 workers, every outcome, one signal at any point, with and without a dependency, both modes. The walker keeps its own set of running jobs and checks I1 to I6 after each event. |
| T2 `worker_count` | Table: CPUs 1, 2, 3, 6, 8, 10, 64 give 1, 1, 1, 2, 2, 2, 2, with the variable unset and empty. Values `1` and `2` are kept. `0`, `3`, `4`, `5`, `02`, `04`, `-1`, `two`, ` 2` are refused with status 2. `run_jobs` refuses 0, 3 and 4 before a job starts. |
| T3 `two_run_together` | 4 queued scripts, each waits up to 10 s for its partner's start file. Passes with 2 workers with a peak of 2, one build and `NOKO_CHECK_WORKERS=1` in every script. With 1 it must fail. With 3 or 4 no script starts. |
| T4 `one_worker_keeps_the_old_order` | Scripts append start and end lines. The file is start 1, end 1, start 2, end 2 and so on, in `matrix.TASKS` order. |
| T5 `first_failure` | 7 tasks, 2 workers. Task 2 exits 9 when tasks 1 and 2 have started. Status 9. Outcomes: task 2 failed, 1 stopped, 3 to 7 not run. No start file for 3 to 7. |
| T6 `finished_tasks_stay_passed` | A task that ended with 0 before the failure is reported as passed. |
| T7 `stop_reaches_every_process` | Through the real `.raven/raven`, a script starts a child in its own session, a child that ignores SIGINT, and an orphan whose environment holds only `HOME` in the run directory. After a failure elsewhere none is alive. The test finds them by pids they wrote to files. |
| T8 `interrupt` | For SIGINT, SIGTERM and SIGHUP: a separate runner process with the tree of T7 is signalled, during builds and during tasks. Exit 128 + signal, all pids gone, masters 0700. Once with its stdout pipe closed first. |
| T9 `output_is_whole` | Four scripts write 20,000 numbered lines each, two at a time, one without a final newline. Each block holds exactly its own lines in order. Also for a failed and a stopped task. |
| T10 `masters` | Changing, adding, relinking or chmod of a master in one of two running tasks fails the run. A change seen only by the final comparison also fails it. A status 9 stays 9. |
| T11 `leftover_is_removed_and_counted` | A passing script leaves an orphan. Outcome passed, `leftover=1`, pid gone. |
| T12 `foreign_processes_are_untouched` | A process of another temp directory with a similar name (`t1` against `t10`) survives. `members` never returns the runner, its group or its ancestors. |
| T13 `suite_jobs_need_their_producers` | No step runs. The prerequisites of every job of `plan("windows")` equal those derived in the test from the build outputs and shared records, with ordinary, driver and reuse edges present. It sees a lost edge that two builds ending together would hide. |
| T13 `windows_plan_in_parallel` | With a recording runner and 2 workers, `plan("windows")` runs the same multiset of commands as with 1 worker. Every binary suite starts after the end of its two builds, every reuse after its producer. A failing build starts no suite that needs it. |
| T14 `wiring` | `mise.toml`: the new task has the exact text below and is once in `[tasks.test]`. `tests/runhost_native.py` yields exactly the build and run vectors written out in the test, for both release values; only the default run's `-o:none` build has `NOKO_TEST_FULL_FLUSH=false`. Controls show that the owner refuses a removed, repeated, unknown or substituted name and that a selection refuses a wrong count, a missing file or an unknown group before any build. The four document builds are the four argument vectors written out in the test. |
| T15 `no_shared_resource_appears` | Scan the seven scripts and the Python files they name, followed through their local imports, for `.bind(`, `.listen(`, `gettempdir`, a write below `"/tmp` and a fixed file directly under `.raven`. The allowed list holds the shared parents of section 4. |

Mutation controls. The check copies `pool.py`, `matrix.py` and `run.py` to a scratch directory, runs the named test on the pristine copy (must pass), on the mutant (must fail with that test named) and on the restored copy. Each edit must match exactly once.

| Mutant | Must fail |
| --- | --- |
| M1 worker limit ignored in `Schedule.next` | T1 |
| M2 a start is allowed after a failure | T5 |
| M3 stop kills only the process group | T7 |
| M4 rule 3 (private directories) removed | T7 |
| M5 a stopped or not run job counts as passed | T5 |
| M6 the status of a failed job becomes 0 | T5 |
| M7 all jobs write to one log | T9 |
| M8 final snapshot comparison removed | T10 |
| M10 `run_jobs` accepts more than two workers | T2 |
| M9 suite dependencies dropped in `run.py` | T13 jobs, naming the missing dependencies, and T13 run |

The T13 run needs the whole plan to pass. It does not while `plan("windows")` requires `odin/flowrun/window.odin` and its test, which are under `odin/flowcore` (REQ-engine-02). The T13 jobs test does not depend on those files.

The task, placed after `verify:cli-matrix`:

```toml
[tasks."verify:parallel-checks"]
description = "Verify the bounded parallel runner of the slow gates: worker limit, first failure, interrupt without survivors, whole output per task, sealed masters, unchanged command plans and mutation controls (see docs/migration/noko-parallel-checks.md)"
depends = ["noko:raven"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
python -B tests/parallel/check.py
python -B tests/cli_verification/check.py
python -B tests/window_verification/check.py
python -B tests/runhost_visibility.py
'''
```

Add `"verify:parallel-checks"` to `[tasks.test]` `depends`, directly before `"verify:packages"`.

## 11. Implementation instructions

1. Write `Schedule`, `worker_count` and T1, T2. Run them.
2. Write `table`, `members`, the stop sequence, `Control`, `call`, `say`, `run_jobs`. Start from `design-probes/stop_prototype.py` in the notes. Paths contain spaces, so match private directories as whole paths: followed by `/`, a space or the end of the text.
3. Change `matrix.py`. Run `tests/cli_verification/check.py` unedited: 32 tests ran at the base and all must pass. If one seems to need an edit, stop and report it.
4. Add T3 to T12.
5. Change `run.py`. Run `tests/window_verification/check.py` unedited (16 tests at the base). Add T13.
6. Change `runhost/check.py`, add `tests/runhost_native.py`, change `documentcli/check.py` and `mise.toml`. Add T14 and T15.
7. Add the mutation controls. Run `mise run verify:parallel-checks`.
8. Timing evidence. Build the four masters once in your own Raven run. Run these with 4 workers through the pool, three rounds, recording the load before and after: `durable_plan_check.py` (no `--legacy` cases if the legacy build is absent), `history_check.py`, `tests/run_progress/check.py`, `odin/runhost/tests/check.py`, each on its `none` binaries. Apply section 8 only to a proven case.
9. Check that `~/.quint/rust-evaluator-v0.8.0` exists and say so in the notes. Then run each once, in this order, recording `uptime` before and after, wall time, exit code and log path: `verify:document-operator`, `test:runhost`, `verify:windows`, and last `verify:cli-matrix` in full. Never run two of them at once.
10. Compare evidence. For each of the seven tasks compare the new block with the earlier serial logs in the notes of `noko-suite-repair` (`final-inventory/verify_cli-matrix-a541d9716cbc-*.log`, `final-logs/verify_plan-questions.log`). Count per task: `Finished N tests`, `Replayed N traces`, `axiom audit ok`, `checked=N failures=0`, stage lines with `exit=`, `ok: mutant` and `negative control` lines. Explain every difference. The merge of custom models may add tests.
11. After the last run, show with `ps` that no process names this checkout's `.raven`.
12. Write `implementation.md` in the notes: commands, exit codes, times before and after with load, evidence comparison, what was not run. Add the measured times to section 12 here.

Run commands in the foreground and wait for them. Use at most 2 workers. Do not commit.

## 12. Expected and measured times

Estimates from the serial times above, assuming that a stage takes as long next to three others as it did alone. On a loaded machine it will take longer.

| Task | Serial before | Estimate with 4 workers | Limited by | Measured, base 87ed07e, load about 45, both modes |
| --- | --- | --- | --- | --- |
| `verify:run-wait` | | | speed build | 1,893 s, exit 0 |
| `verify:cli-matrix` | about 4,070 s, last task incomplete | 1,900 to 2,300 s | slowest build, then launch-profiles | 3,002 s, exit 1; after the repair below 4,701 s, exit 0, all seven passed |
| `verify:windows` | 2,877 s | about 1,200 s | speed build, then `cli_check.py` | 2,754 s, exit 0 (an earlier run failed and was repaired) |
| `test:runhost` | 1,990 s | about 1,000 s | speed build, then cli-speed | 3,148 s, exit 0 |
| `verify:document-operator` | 1,400 s | about 700 s | slowest speed build | see the implementation notes |

**No speedup is proven.** The estimates were not met. The serial times come from another run at an unrecorded load, and these runs shared the machine at a load of about 45 on 10 CPUs. A speed build alone took 1,099 to 2,055 s here against 235 to 598 s in the earlier logs, so the numbers cannot be compared. No serial run was made at the same load.

The first matrix run failed in `history_check.py`: its 1.5 s deadline passed before the crash cut. Under the rule of section 8 it is now 10 s with a 10.5 s sleep. The expected results did not change.

### Default mode, base 3f1178b

| Run | Workers | Seconds | Load (1 min), before and after |
| --- | --- | --- | --- |
| `verify:windows` | 4 | 831 | 31, 42 |
| `verify:windows`, run directly after | 1 | 1,813 | 42, 49 |
| `verify:cli-matrix`, all seven passed | 4 | 2,083 | 45, 32 |
| `test:launch-profiles` alone | 1 | 1,772 | 33, 24 |
| `test:runhost`, `verify:document-operator` | 4 | 787, 165 | 18 to 30 |

The `verify:windows` pair passed the same 27 phases. The serial run had the higher load, so the ratio of 2.2 is not a clean measure. In the matrix `test:launch-profiles` took 2,010 of 2,083 s, so it is now the limit; no serial matrix run was made in the default mode.

## 13. Open after this slice

- `launch_profiles.sh` and `cli_check.py` as lower limits, `verify:workflow-http` and `verify:research-threads` inside.
- One limit across several mise jobs.
- Linux: rule 3 relies on `ps -E` of macOS. Elsewhere only rules 1 and 2 apply. These gates run on macOS today.
- SIGKILL of the runner leaves its children running.
- The full aggregate `test` is not run by this slice.
- No speedup at equal load: a serial and a pooled run of the same gate on an idle machine are still needed.
- No release run (`ODIN_CHECK_RELEASE=1`) of a compiling gate on base 3f1178b.
- `tests/parallel/check.py` takes about 250 to 320 s at this load, against a target below 90 s.
