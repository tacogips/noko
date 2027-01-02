# Checks that no longer match the product (noko-p3-harness)

Base `56b927c`. Every failure of this slice is a wrong check. No production Odin
file changes. One Odin unit test, Python checks, shell scripts, two golden or
expected texts, one mise description and prose change.

`R` = the workflow root, `R/notes/noko-phase3/run1` = the reference run.

## Current gap

Line numbers are those of the base commit.

| # | Failure | Verdict | Cause | Evidence |
| --- | --- | --- | --- | --- |
| 1 | `noko workflow --help` differs in verify:discovery, verify:search-operator, preserve stage of test:flowrun, test:planhost, test:flowapi | Check wrong | 78f7ecb rewrote the help on purpose (`noko-help.md` section 5); d967a1c added the `convert` line | Binary prints 5431 bytes, SHA-256 `7448659f8a66a726d0fc6c27bdda9c45a3799761cedab3565c3d58ace94d6198`. The section 5 text with the `convert` line inserted has the same hash |
| 2 | verify:discovery wants `noko storage s3` refused | Check wrong | 3cba8b0 added the command; the row dates from a89b738 | `noko-s3-live.md:191`: no arguments, `--help` and `-h` print `USAGE`, exit 0 and touch nothing. `tests/storage_s3/check.py:1001-1005` requires the same |
| 3 | verify:run-wait: runstate lacks odin/flowrun | Check wrong | ef81a12 moved the pure code to `odin/flowcore` | `tests/cli_verification/run_wait.sh:5`; the correct rule is already at `mise.toml:682` |
| 4 | verify:parallel-checks: `odin/flowrun/window.odin: missing`, t13, M9 | Check wrong | ef81a12; the count of 49 also predates the 50th runhost window test (0a94b3c) | `tests/window_verification/{plan,run,check}.py`, `mise.toml:1630` |
| 5 | verify:run-wait, `overlapping_writers_on_one_description_take_turns`: got 65537, expected 1. Hidden behind row 3 until that was repaired | Check wrong | eeb1ec5 added the test without running it | XNU sets `FWASWRITTEN` (0x00010000, Kernel.framework `sys/fcntl.h:139`) at the first write and F_SETFL cannot clear it. A C program shows 1 before and 0x10001 after one write, also after F_SETFL with 1. `odin/connectors/host/output_darwin_test.odin:25-28` already compares without that bit |
| 6 | verify:parallel-checks, control `M9 suites need nothing` survives `test_t13_windows_plan_in_parallel`. Hidden behind row 4 | Check too weak | 0b1a563 made the default run build one mode; then both fake builds start first, sleep 1.5 s each and end together, so no suite can start early | 4 of 4 executions of the mutant passed. `noko-parallel-checks.md:14` names the weakness |

Places that hold the old help text: `odin/operator/tests/check.py:1265` (also run
by `tests/searchcli/check.py:194`), `odin/flowrun/check.py:487-492`,
`odin/flowrun/tests/check.py:825-828`, `odin/planhost/tests/check.py:273-274`,
`odin/flowapi/check.py:477-478`.

ef81a12 also lost coverage silently. run-wait and the fanout window gate run the
`odin/flowrun` tests, but the question and window tests now live in
`odin/flowcore` (45 tests). Both must run that package too.

### Found by the search, same class

| Place | Fault | Today |
| --- | --- | --- |
| `tests/app_shell/harness.py:36,39` (COUNTS) | flows 30, settings 21; the sources and mise rows have 33 and 23 since 98c3258 (APP-PLAN-124) | `harness_test.py`: 4 of 33 fail |
| `tests/known_faults_runtime/check.py:49` | `HOOKINTAKE_TESTS = 22`; `odin/hookintake` declares 23 since db4ef44 | would fail when run |
| `tests/data_steps/mutations.py:54` (M3) | the edited text must occur once; since e4e6f29 it occurs twice in `sleep_host_darwin.odin:44,61` | executed: refused with "found 2 times" |
| `scripts/migration/verify.py:35` | requires odin/flowrun for runstate | would fail when run |
| `odin/storagecli/sys_darwin_test.odin:229` | row 5 again: the flags are compared exactly after real writes to the pipe | executed: 1 of 23 tests fails, so verify:storage-soko fails |
| `scripts/migration/durable.py:46`, `odin/runstore/replay_stage.py:24` | prose names flowrun for code now in flowcore | misleading only |

### Open phase 3 findings taken here

| Finding | Fault |
| --- | --- |
| REQ-documents-07 | `tests/worker_settings/check.py:121,126,194` and `tests/web_settings/check.py:124,196` shorten the 1800 s allowance to 60-900 s and kill healthy work on a loaded machine |
| DOC-R89 | `odin/flowgraph/tests/check.py:61,281` allow 20 s, `odin/diffgraph/check.py:212,248` allow 60 s |
| DOC-R85 | `tests/web_editor/judgments.py:79` refuses a correct failure report when the trace or runner path contains `Replayed 3` or `memory error` |
| ENG-R141 | `odin/runstore/check.py:250-251`: standalone, `binaries` is `evidence`, so the output file and the staged folder are both `replay-unarmed` |
| CONNECT-P18-020 | `tests/web_actions/http.py:132-135`: a failing `os.fdopen` leaks the descriptor |
| SVC-D154 | `tests/graphql_models/check.py:330`: owners started through `lp.spawn` survive a failed case; only the `main` of launch_profiles ends them |
| REQ-engine-14 | same as row 4: 49 against 50 |

The allowances only decide when a child is given up. They are not product limits
and not accepted results. A child that times out still fails the check.

## User journey

An engineer runs `mise run verify:discovery` (or another gate below) on a correct
checkout and gets exit 0. If someone changes the workflow help, every gate that
prints it fails and names `odin/flowgraph/tests/workflow_help.golden`. They
review the new text and edit that one file. If a window test is lost, renamed or
moved, the quick and full window gates fail before any long run starts.

## Invariants

- I1. One file holds the expected workflow help. All consumers compare exit 0,
  the exact bytes on standard output and an empty standard error.
- I2. The golden is authored from the reviewed design, never written by a check
  or from the binary.
- I3. `storage s3`, `storage s3 --help` and `storage s3 -h` give identical bytes,
  exit 0 and change nothing. Other wrong tails stay refused with exit 2.
- I4. runstate and runstore never reach odin/flowrun or odin/adapter.
- I5. The oracle in `window_verification/check.py` stays written by hand and
  imports no expectation from `plan.py` or `run.py`.
- I6. No assertion is removed, no accepted result is widened and no case skipped.
  The single removed refusal (`storage s3`) is replaced by stricter checks.
- I7. A flag comparison after a real write leaves out only `FWASWRITTEN`, on both
  sides. Every other bit, O_NONBLOCK included, stays compared.
- I8. The T13 run orders its fake builds by events, not by equal sleeps: one driver
  build stays open until all steps that do not need it have ended.

## Package boundaries and public API

No package, import, exported name or command changes. New test-only names:

```python
# tests/launch_profiles/check.py
def drain() -> int     # ends every owner in procs, empties it, returns how many outlived SIGKILL
# tests/web_actions/http.py
Spool(folder, label, opener=os.fdopen)
```

## Ownership and failure paths

- `Spool` owns the mkstemp descriptor until `opener` returns a file; from then on
  the file owns it. If `opener` raises, the constructor closes the descriptor and
  re-raises the same error. The log file stays as evidence.
- `launch_profiles.procs` owns each process from `spawn` until `drain`.
  graphql_models drains in `finally`, then runs `mc.cleanup()` even if the drain
  raises. A case error stays the reported error.
- The golden is opened read-only. A missing file fails the check.
- No Odin allocation, thread or foreign call is added. `#load` data is static.

## Lean and Quint

None. No state machine, transition or arithmetic changes. The existing proofs and
models stay in their tasks and must still run.

## Acceptance tests

| Test | Expectation comes from |
| --- | --- |
| Workflow help in the five stale places, flowgraph and help_guides | `noko-help.md` section 5 plus the `convert` syntax as parsed by `odin/workflowconvert`; the hash above |
| `HELP_TEXT` equals the golden (`flowgraph_test.odin`) | same; the hand-written action list of 39 stays beside it |
| Three `storage s3` forms | the nine command rows of `noko-s3-live.md` "Command line", `chmod 600`, and the exit code names of its table |
| `storage s3 copy`, `storage s3 --help extra` | exit 2, empty stdout, the exact error line below |
| Window plans | the hand-written lists in `check.py`; 14 + 50 + 11 + 10 + 11 focused = 96 |
| Full tests of the combined window plan | 16 before, plus one flowcore run per mode = 18 |
| app_shell, hookintake counts | number of `@(test)` in the sources |

### Mutation controls

Do each one in a scratch copy or with a scripted child, never in the checkout.

- C1. Drop the `convert` line from the expected bytes: every help consumer refuses.
- C2. Change one byte of the help and keep its first line: the consumers that used
  `startswith` (operator, flowapi) refuse.
- C3. In a window plan, use odin/flowrun as the runstate requirement, or drop the
  full flowcore step: `matches` in `check.py` refuses.
- C4. Runhost count 49 or 51: refused (the existing step control, moved to 50).
- C5. M3 of data_steps is caught by `a_cancelled_sleep_never_succeeds`. Already
  tried with the new anchor: unedited copy passes, edited copy is caught.
- C6. `diverged`: a path containing `Replayed 3` and `memory error` is accepted; the
  same report followed by a real `Replayed 1 traces (...)` line or a real
  `memory error: ...` line is refused.
- C8. The existing M9 control: with `needs = []` in `run.py`, the T13 run fails in
  every execution because a suite starts while the held driver build is open.
- C7. `Spool` with an opener that raises: the same error arrives and the
  descriptor is closed (`os.fstat` raises EBADF).

C3, C4, C6 and C7 become permanent controls. C1 and C2 are run once and recorded
in the notes.

## The mise task `verify:discovery`

It exists at `mise.toml:366` and is already in `[tasks.test] depends`. **Leave it
byte for byte as it is.** Both runs of `odin/operator/tests/check.py` read the
golden, so no step is needed. Its content is: the five dependency rules, the Lean
proof, the operator, clispec and consumer runs per mode, the operator check on
`$check_noko`, the storage sibling and help test, the `noko-none` build and its
operator check, `quint_check.py`, `check_link.py` and `check_cli.py`.
The only mise.toml change is the number in the `test:window-quick` description.

## Gekko gaps

None. No Metal or low-level code is involved. Duplicates of Emaki or Bukko code: none.

## Implementation instructions

Work in this order. Paths are relative to the checkout.

**A. Workflow help**

1. Create `odin/flowgraph/tests/workflow_help.golden`. Copy the fenced block that
   starts with `usage: noko workflow ACTION` from section 5 of
   `docs/migration/noko-help.md`. Directly after the line
   `  validate     [--check-agent] --file FILE` insert
   `  convert      PATH... [--base PATH]... [--dir DIR] [--output text|json]`.
   End with one LF. Confirm 5431 bytes and the SHA-256 from the table above. If it
   differs, correct the copy; do not redirect the binary into the file.
2. In each consumer read it as bytes with
   `(ROOT / "odin/flowgraph/tests/workflow_help.golden").read_bytes()`, using that
   file's own name for the checkout root, and name the file in the failure text:
   - `odin/operator/tests/check.py:1265`: take `("workflow", "--help")` out of the
     prefix table `DEDICATED`. Beside the loop that reads the table, check
     `workflow --help` for exit 0, exact bytes and empty stderr. Repeat there any
     other assertion that the loop makes for its rows.
   - `odin/flowrun/check.py:489`: `want` becomes the golden bytes.
   - `odin/flowrun/tests/check.py:826-828`: compare with the golden bytes.
   - `odin/planhost/tests/check.py:273-274`: same.
   - `odin/flowapi/check.py:477-478`: replace `startswith` by
     `(rc, out, err) == (0, golden_text, "")`. `cli` returns text, so decode the
     golden as UTF-8.
   - `odin/flowgraph/tests/check.py:103-113`: expect the golden for `--help` and
     `-h`. Keep the `ACTIONS`, `HELP_HEAD` and `convert` checks.
   - `tests/help_guides/check.py:245-250`: `--help` equals the golden. Keep the rest.
3. `odin/flowgraph/flowgraph_test.odin`, `test_command_surface`: add
   `testing.expect(t, HELP_TEXT == #load("tests/workflow_help.golden", string), "help differs from tests/workflow_help.golden")`.
   Check whether any script stages a copy of `odin/flowgraph` without its `tests`
   folder (`grep -rn "flowgraph" --include='*.py' tests odin scripts`, look for
   copytree, ignore patterns and lists of files). Such a stage that compiles the
   tests must also copy the golden.
4. Run C1 and C2 with a scratch copy of the golden.

**B. Storage**

5. `odin/operator/tests/check.py:1946`: remove only `["storage", "s3"]` from
   `ST_REFUSED`.
6. After the `ST_REFUSED` loop and before the final `tree(SCRATCH) == snapshot`
   check, for each of `["storage","s3"]`, `[..., "--help"]`, `[..., "-h"]`:
   exit 0, empty stderr, the same stdout for all three, stdout starts with
   `usage:\n`, `tree(SCRATCH) == snapshot`, no SENTINEL file, no CANARY in the
   output, and stdout differs from `EXPECTED` and `sroot.stdout`.
7. Write the nine command rows (with the continuation row of `login`) into the
   check by hand from `noko-s3-live.md` "Command line", each indented by two more
   spaces, and require that block verbatim directly after `usage:\n`. Also require
   `chmod 600` and every exit code name of the design table.
8. For `["storage","s3","copy"]` and `["storage","s3","--help","extra"]` require
   exit 2, empty stdout, an unchanged tree, no SENTINEL, and stderr exactly
   `{"error":{"code":"USAGE","message":"Bad arguments. Run: noko storage s3 --help"}}`
   with one LF.

**C. Run-wait**

9. `tests/cli_verification/run_wait.sh:5`: replace `--require odin/flowrun` by
   `--require odin/flowcore --forbid odin/flowrun --forbid odin/adapter`. Keep the
   other forbids.
10. In the loop, before the flowrun line, add
    `odin test odin/flowcore -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$work/flowcore-wait-$mode"`.
    Keep the flowrun line. flowcore needs no `-custom-attribute`.

**D. Window verification**

11. `mise.toml:1630`: `95 counted` becomes `96 counted`.
12. `tests/window_verification/run.py`: runhost 49 to 50 in `QUICK_UNIT` (line 39);
    `flowrun.` to `flowcore.` (line 83); `odin/flowrun/window_test.odin` to
    `odin/flowcore/window_test.odin` (line 145).
13. `tests/window_verification/plan.py`:
    - line 26: prefix `flowcore.`.
    - lines 110-113: runstate needs `odin/flowcore`; put `"--forbid", "odin/flowrun",
      "--forbid", "odin/adapter"` before `"--forbid", "odin/flowapi"` for both packages.
    - line 133: both `require` paths in `odin/flowcore`.
    - line 135: `test("flowcore", mode, label="window", focused=True),
      test("flowcore", mode), test("flowrun", mode),` then the rest unchanged.
    - line 150: focused test of `flowcore`.
    - line 66 stays: only flowrun takes the custom attributes.
14. `tests/window_verification/check.py`, by hand:
    - line 29: prefix `flowcore.window_`. Line 41, `FORBID`: starts with
      `--forbid odin/flowrun --forbid odin/adapter `.
    - lines 52 and 115: runstate requires `odin/flowcore`.
    - lines 74, 131, 132, 411: window files in `odin/flowcore`.
    - lines 77, 90, 133: focused command on `odin/flowcore` without `{RAVEN}`.
    - after line 77 add `f"odin test odin/flowcore -vet -o:{m} {SAFE} -out:{{work}}/flowcore-{m}",`
      and after line 133 the same with `none`.
    - line 100: runhost 50. Line 266: 18. Line 359: `"50 tests"` and `50 + step`.
      Line 499: 96.
    - add C3: a plan whose runstate boundary requires `odin/flowrun`, and one
      without the full flowcore step, are refused by the comparison that the
      neighbouring dropped-command controls use.
    These edits, without C3, passed 18 of 18 in a scratch copy.
15. `docs/migration/noko-window-verification-reuse.md`: lines 14, 19, 20, 41 name
    flowcore; the full row at line 20 adds flowcore and its 8 becomes 10; line 35
    reads "from 20 to 18"; line 47 has runhost 50 and 96 total.
    Where `docs/migration/noko-fanout-window.md:51,149` names the window files, use
    `odin/flowcore`.

**E. Siblings**

16. `tests/app_shell/harness.py`: `"appscreens/flows": 33`, `"appscreens/settings": 23`.
17. `tests/known_faults_runtime/check.py:49`: 23.
18. `tests/data_steps/mutations.py`, M3: old text `"\t\tif fr.job_cancelled(job) {"`,
    new text `"\t\tif fr.job_cancelled(job) && false {"`. Two tabs select the check
    in the wait loop, which is the one the control is about.
19. `scripts/migration/verify.py:35`: require `odin/flowcore`, forbid `odin/flowrun`
    and `odin/adapter`, keep the rest. `scripts/migration/durable.py:46`:
    `odin/flowcore/plan.odin`. `odin/runstore/replay_stage.py:24`: the comment reads
    `runstore -> runstate -> flowcore -> flowgraph -> flowplan`.

**F. Phase 3 findings**

20. `tests/worker_settings/check.py:121,126,194`, `tests/web_settings/check.py:124,196`:
    delete the `timeout=` argument, so `run` uses its 1800 s.
21. `odin/flowgraph/tests/check.py`: `CHILD_ALLOWANCE = 1800` near the top, used at
    lines 61 and 281. `odin/diffgraph/check.py`: the same constant at 212 and 248
    and as the default of `run` (line 50).
22. `tests/web_editor/judgments.py`, `diverged` only. Before the
    `REPLAYED`/`memory error` search, replace the caller's exact `path` and `runner`
    by `"\0"`, the longer one first, and search that text. Everything after it still
    uses `plain`. Leave `replayed` and the patterns as they are: loosening them to
    line starts would accept records that are refused today. Add C6 to
    `check_replay_judgments` in `tests/anydoc/check.py`, beside the existing cases.
23. `odin/runstore/check.py:251`: stage under `evidence / "replay-unarmed-tree"`.
24. `tests/web_actions/http.py`, `Spool.__init__`: take `opener=os.fdopen`; on any
    exception from it, `os.close(number)` inside `contextlib.suppress(OSError)`, then
    `raise`. Add C7 next to the existing controls that use `recording_spools`.
25. `tests/launch_profiles/check.py`: move the loop at 1016-1027 into `drain()`.
    It counts the `TimeoutExpired` cases, clears `procs` and returns the count.
    `main` does `check(drain() == 0, "an owner process outlived its case")`; if that
    changes the printed `checked=` total and a caller pins it, call `check` only
    when the count is not 0. In `tests/graphql_models/check.py` the `finally` is:
    `try:` drain, and `check(False, ...)` if the count is not 0; `finally:`
    `mc.cleanup()`.

**G. Verify and report**

26. Fast checks first: `python -B tests/window_verification/check.py`,
    `python -B tests/app_shell/harness_test.py`,
    `python -B tests/help_guides/check.py source`.
27. Then, one after the other: `verify:parallel-checks`, `verify:run-wait`,
    `test:planhost`, `test:flowapi`, `verify:check-modes`, `verify:packages`,
    `verify:discovery`.
28. Then the tasks around the other edits, through their own mise tasks:
    verify:search-operator, preserve stage of test:flowrun, and the tasks that run
    data_steps/mutations, known_faults_runtime, anydoc, diffgraph, runstore, web_actions,
    worker_settings, web_settings, graphql_models, launch_profiles and
    verify:windows. Report every one that was not run as not run.
29. Run `python3 -B "$R/shared/odin-safety/check.py" --base 56b927c`.
30. Write results, log paths and the C1/C2 output to the notes. If a gate fails for
    a reason listed under "Left open", record it and do not work around it.

**H. Added after the first gate**

31. `odin/flowrun/write_darwin_test.odin` and `odin/storagecli/sys_darwin_test.odin`:
    compare without `FD_WAS_WRITTEN` (I7).
32. `tests/parallel/check.py`, `Windows.execute`: hold one driver build (I8), and
    bring the T13 text of `noko-parallel-checks.md` in line.

Never raise a count without counting `@(test)` in the sources first.

## Left open

- Slice noko-p3-units: test:flowplan, test:runstate, the same flag fault in
  `odin/webcli/output_darwin_test.odin:194` and
  `odin/connectors/apple/output_darwin_test.odin:100` (both fail here, both repaired
  there). `overlapping_writers` is repaired in both slices with the same text, because
  verify:run-wait of this slice runs it.
- That slice also adds a second golden, `odin/flowrun/tests/workflow_help.golden`. At
  the merge keep only `odin/flowgraph/tests/workflow_help.golden` (I1).
- `odin/providertransport` fails 3 of 158 tests, twice in a row, not examined:
  a_partial_race_leaves_a_retained_worker_that_is_finished,
  a_refused_contender_strands_nobody and
  two_drainers_of_one_child_never_poison_the_slot (`launch_darwin_test.odin`).
- Also in noko-p3-units: verify:session-diff, the runhost `monitor_release` failures
  and the `workflow_convert_darwin.odin:704` warning.
- Product defect, not in either brief: `noko notion` is dispatched at
  `odin/cmd/noko/main.odin:702` but missing from `SERVICE_RESERVED`
  (`service_serve.odin:25`), so verify:catalog-admission fails.
- Seen failing in the reference run and not examined to the end:
  verify:git-finalize (`error: workspace` instead of `error: unknown`),
  verify:work-handover, verify:durable-routes.
- Findings in Odin test fixtures that matter only after another failure:
  REQ-services-10, ENG-R086, R093, R094, R095, R105, R108, R146, SVC-S32, SVC-D163,
  SYS-B51, R155, R160, R174, R182.
- Not run by the design role: the full gates of steps 27 and 28. Run separately and
  passing: `quint_check.py`, `check_link.py` and `check_cli.py` of verify:discovery,
  `wait_check.py` (165 checks) and `odin/runstate/wait_check.py` of verify:run-wait,
  the 45 flowcore tests, and the focused window list on flowcore.
