# noko-p3-units: repair the unit and check failures of the first full build

Base commit `56b927c`. Phases 1 and 2 were written without building, and this slice repairs what
the first build and test run found in the unit suites. "Seen" below means a command was run for this
design; "prototype" means the fix was run in a scratch copy of the tree. The design was written
before anything was applied; section 11 has since been implemented, and section 12 stays open.

## 1. Verdicts

| # | Failing check | Wrong side | Caused by |
| --- | --- | --- | --- |
| 1 | `flowplan.git_graph_rules` | check | `7b2e026` wrote it against the entry rule of `ef36ed0` |
| 1b | `odin/flowplan/check.py`, stage boundaries (hidden behind 1) | check (replay consumer) | `354e3e6`, `9b6f091`, `5bb4574` added denials, replay not updated |
| 2 | `runstate.a_data_plan_needs_the_version_four_header` | check | `9b6f091`, carried over by `ef81a12` |
| 3 | `flowrun.overlapping_writers_on_one_description_take_turns` | check | `eeb1ec5` |
| 3b | the same fault in `odin/webcli` and `odin/connectors/apple` | check | `473bf6f`, `3e2cb7f` (last commits of the files) |
| 4 | `sessiondiff.a_failed_command_closes_its_sibling_in_the_same_record` | check | fixture of `354e3e6`, rule changed by `9b6f091` |
| 5 | `runhost.monitor_usage_reports_no_total_from_a_session_that_did_not_release` | check | `d21b62d` |
| 5b | `test:runhost` spends about 6 minutes in one suite | cost of the device flush, and repeated full runs | section 2.6 |
| 6 | compiler warning at `odin/cmd/noko/workflow_convert_darwin.odin:704` | no fault; the code is made plain | `5bad8a8` |
| 7 | `noko workflow --help` bytes (hidden, in `test:runhost` and `test:flowrun`) | check | `78f7ecb`, on purpose |

No product defect was found. Production Odin still changes in two places: item 6, and the
test-only flush switch of item 5b, which leaves every product binary as it is.

## 2. Verified gap and evidence

### 2.1 flowplan

* `odin/flowplan/git_test.odin:126` expects `Role_Conflict` for a push node used as the entry.
  `odin/flowplan/graph.odin` (about 419-423, since `ef36ed0`) refuses any entry that is not a literal or
  fail node, before `plan.odin:141` calls `check_git` (`git.odin:109`). `odin/flowplan/design.md`
  lines 55 and 96 state that rule, so the graph is right and the answer is `Invalid_Entry`. The entry
  clause in `check_git` stays as a second line of defence.
* `odin/flowplan/replay/main.odin:103` switches on `d.denial` without the later members `Command`,
  `Kind` and `Dynamic_Items` (`diagnostic.odin:32`), so it does not compile. The run stopped at the unit
  test and never showed this. Seen: `check.py` exits 1 at "boundaries".

### 2.2 runstate

`odin/runstate/data_step_test.odin:10` builds a plan whose entry is a pass node. `flowcore.plan_compile`
requires a literal or fail entry, so the fixture is `Invalid_Plan` before the version 4 header is
looked at.

### 2.3 Flags of a written descriptor

Seen with a small C program: a fresh pipe end answers `F_GETFL` with `1`. After one plain `write`, with no
`F_SETFL` at all, both descriptors of that description answer `0x10001`. `F_SETFL 1` leaves the bit set,
`F_SETFL 0x10001` on an unwritten pipe does not set it, and an empty write does not set it either. The bit
is XNU's `FWASWRITTEN`. The product cannot set or clear it, and `write_nonblocking`
(`odin/flowrun/host_darwin.odin`, about 310-335) restores the flags correctly.

`odin/connectors/host/output_darwin_test.odin:25-28` already masks this one bit. The tests that do not:

* `odin/flowrun/write_darwin_test.odin:292` and `:307`;
* `odin/webcli/output_darwin_test.odin:191-194`. Seen: 1 of 25 tests fails;
* `odin/connectors/apple/output_darwin_test.odin:100`, helper `borrowed`. Seen: 1 of 28 tests fails.

Checked and not affected: `odin/connectors/host` (44 pass), `odin/aicli` (75 pass), the read end in
the Apple `system_darwin_test.odin`. The specialist matrix in `odin/cmd/noko` first writes through
`note_prime`; by reading only, its tests were not run.

### 2.4 sessiondiff

`odin/sessiondiff/command_test.odin:36` sets `r.plan.commands = 2`. Since `9b6f091`,
`odin/runstate/journal.odin:122` compares the header with `flowcore.plan_versioned(plan)`, which reads
`plan.versioned`. Production fills it in `odin/flowplan/local/view.odin:185`, one for each step of a
versioned kind. In the fixture two steps share the command node, so the value is 2.

### 2.5 Monitored run

`odin/runhost/monitor_release_darwin_test.odin:59` runs on `pd_platform`, whose clock always answers 1000
and whose wait does nothing. The monitor commits Start only at a millisecond strictly later than
Dispatch (`progress_drive_darwin.odin`, `mon_start` and `mon_fresh_sample`). With a frozen clock Start is
never committed, no usage receipt exists and every total is 0. The failure says nothing about session
release. With the real clock the original assertions pass (prototype, 6 repetitions in parallel).

### 2.6 Where the runhost time goes

The package has 545 tests: 542 in the ordinary build, and 3 `cut_*` tests in
`cuts_darwin_test.odin` that exist only with `RUNHOST_DRIVER=true` and run in `verify:progress-cuts`, a
dependency of `test`.

| Measurement | Result |
| --- | --- |
| whole suite today | about 350 s |
| sum of single tests, five at a time | 477 s |
| the same with `F_FULLFSYNC` answering at once | 62.7 s |
| prototype: whole suite, one thread, plain `fsync` instead of `F_FULLFSYNC` | 542 pass in 42.5 s |

So about 87% is waiting for the drive cache. It is neither sleeping nor computing. The tests observe return values, file
contents and flush counts. None can observe a power loss, which is all the device flush adds.

The second waste is repetition. These run the whole suite in the same mode:

| Site | What it is about |
| --- | --- |
| `tests/runhost_native.py` | the suite itself; **this is the owner** |
| `odin/runhost/check.py:359` `stage_alloc_failure` | `allocation_failure_is_clean`, but it accepts any run with at least 9 tests |
| `odin/runhost/check.py:784` `native-debug`, `:803` `native-speed` | nothing beyond the owner, in the same task |
| `tests/cli_verification/launch_profiles.sh:18` | profiles, access rules, step grants |
| `tests/cli_verification/model_switch.sh:11` | model selection |
| `tests/cli_verification/durable_plan.sh:32` | plan admission, reads and pins |
| `tests/cli_verification/durable_routes.sh:17` | HTTP agent routes, step authority |
| `verify:answer-cross` in `mise.toml` (about 1660) | control answers, cancellation, waits |
| `tests/window_verification/plan.py:118` | windows; left open, section 11 |

### 2.7 Help text

`78f7ecb` replaced the text of `noko workflow --help` on purpose. `docs/migration/noko-help.md` section 12
names three stale checks: `odin/flowrun/check.py:488`, `odin/flowrun/tests/check.py:825-828` and
`odin/planhost/tests/check.py:273-274`. It proposes a prefix comparison, which is weaker than the old exact
one, so this design uses a golden file instead. Seen: in `odin/runhost/check.py`, `flowrun-native`
(item 3) and `flowrun-cli-debug` (this item) are the only failing stages, with its two whole-suite
stages skipped.

## 3. User journey

A maintainer runs `mise run test:runhost`. The owner step runs all 542 tests in under a minute on a machine like
this one and names any test that did not run. The later stages do not repeat it. `mise run
test:model-switch` then runs the 10 model tests with the real device flush, not all 542. A new test in
`odin/runhost` runs in the owner without registration. A new test in a selected file makes that group
fail until its count is updated, so a group cannot silently shrink or grow. Users of `noko` see no change.

## 4. Invariants

1. Every product binary, crash driver and replay flushes with `F_FULLFSYNC`. No define can turn it off outside
   `odin test` or `-build-mode:test`.
2. Only the owner's `none` build turns the flush off. `odin/runstore`'s own suite, every selection,
   every `speed` build and every release run keep the real flush.
3. The owner passes only if the set of finished test names equals the set of `@(test)` names in the
   sources minus exactly the three driver-only tests, each finished once and successful.
4. A selection passes only if exactly the tests of its files ran, and the number equals the written
   number.
5. In a flag comparison only bit `0x10000` is ignored, and only for `F_GETFL`.
6. No assertion is removed, no accepted set widened, no test skipped, no limit raised.

## 5. Package boundaries and API

No public API and no import changes. No new Odin package. Both of these are package private:

```odin
// odin/runstore/barrier_darwin.odin and odin/runhost/fs_darwin.odin
// Unit tests may trade the device cache flush for a plain fsync, because no test
// can observe a power loss. Every other build always flushes the device.
when ODIN_TEST {
	@(private) FULL_FLUSH :: #config(NOKO_TEST_FULL_FLUSH, true)
} else {
	@(private) FULL_FLUSH :: true
}

// odin/cmd/noko/workflow_convert_darwin.odin
convert_prepare :: proc(command: wc.Command, working: string, watch: ^Convert_Watch) -> (prepared: Convert_Prepared, ok: bool)
```

`runhost` and `runstore` each keep their own `fullsync`, as today. A shared package for two constants
would add a dependency without removing the duplicate calls.

New check code: `tests/runhost_select.py` (section 8) and `odin/flowgraph/tests/workflow_help.golden`.

## 6. Ownership and failure paths

* `Convert_Watch` moves to the frame of `convert_run_with`, which outlives `convert_prepare`. Its `failed`
  flag is still read after each request. The returned strings and slice do not hold the allocator. This
  removes the address of a local that the compiler warned about; it was never used after return.
* `fullsync` still reads `errno` right after the call, before the cost counter. A failed plain `fsync`
  goes through the same mapping. `full_flushes` still counts every request.
* The owner treats a missing summary, a nonzero exit, a failed, repeated, missing or unknown name as a failure
  and prints the difference. A build failure stops before anything runs.
* There are no new threads, allocations, handles or callbacks.

## 7. Lean and Quint

Nothing new. The slice adds no state transition and no arithmetic. The existing proofs and models
keep running, and the replay repair of item 1b is what allows the flowplan model to replay again. Do not
edit `design.md`, `design-review.md` or proofs of flowplan, runstate or runhost; their digests are
checked.

## 8. Test selection

`tests/runhost_select.py GROUP MODE OUT`, run from the checkout root:

| Group | Files in `odin/runhost` (tests) | Total |
| --- | --- | --- |
| `launch-profiles` | `profile_test` 11, `profile_route_test` 7, `profile_workdir_test` 2, `profile_history_read_test` 2, `access_rule_test` 6, `step_grant_test` 8 | 36 |
| `model-switch` | `model_test` 7, `model_review_test` 1, `model_reply_darwin_test` 2 | 10 |
| `durable-plan` | `admit_test` 2, `admission_input_test` 3, `binding_plan_test` 3, `plan_decide_test` 4, `plan_reads_darwin_test` 10, `question_pin_test` 2, `pin_final_darwin_test` 1 | 25 |
| `durable-routes` | `http_host_test` 21, `step_authority_darwin_test` 1 | 22 |
| `answer-cross` | `control_test` 4, `instance_cancel_darwin_test` 10, `wait_parse_test` 4, `cancel_release_darwin_test` 2 | 20 |

Measured with the real flush, without the build: 5.8, 0.7, 1.5, 22.5 and 4.8 s. The table holds the count of
each file, not only the total.

Every test still runs somewhere: the owner runs all 542 and proves it by name, and the 3 driver-only
tests run in `verify:progress-cuts`. The groups only repeat what their task is about.

## 9. Acceptance

| Test | Expected | Where the expectation comes from |
| --- | --- | --- |
| `flowplan.git_graph_rules`, push entry | `Invalid_Entry` | `odin/flowplan/design.md` lines 55 and 96 |
| `flowplan` replay | compiles, all stages of `check.py` pass | exhaustive switch; the model cannot produce the three denials |
| `runstate` version 4 header | unchanged assertions | header rule at `journal.odin:122` |
| flags after a write, three packages | equal to before in every bit but `0x10000` | the C program of section 2.3 |
| `sessiondiff` sibling | unchanged assertions | two steps share one command node |
| monitored totals | launched 1, reported 1, 500,000,000 nano units, complete | the usage written in the fake agent's own script |
| owner | 542 names, equal to the source scan | text scan, independent of the test runner |
| `noko workflow --help` | 5431 bytes, 68 lines, SHA-256 `7448659f8a66a726d0fc6c27bdda9c45a3799761cedab3565c3d58ace94d6198` | reviewed text in `odin/flowgraph/help.odin` |
| product flush | a `noko` built **with** `-define:NOKO_TEST_FULL_FLUSH=false` still passes command `0x33` to `fcntl` in both `fullsync` procedures | disassembly with `otool -tV` |

Results of the prototypes: flowplan 121, runstate 111, sessiondiff 28, flowrun 111 and runhost 542 tests pass;
webcli and connectors/apple exit 0; `odin/flowplan/check.py` exits 0; the convert warning is gone; the product
flush was confirmed by disassembly.

Mutation controls. Apply each in a scratch copy and expect the named test to fail. 1 to 5 were run for this
design and were all caught:

1. `write_nonblocking` restores `held | O_NONBLOCK`: the flowrun writer test (got 5, want 1).
2. webcli drops its flag restore: the webcli output test (got 5).
3. `monitor_usage_released` ignores a failed `cleanup_session`: the monitor test, at each release.
4. `runstate.create` without the `plan_versioned` comparison: the version 4 header test.
5. The graph admits a git node as entry: `git_graph_rules` (got `Role_Conflict`).
6. Owner: remove one finished name, repeat one, add an unknown one, or drop one driver-only name from the
   exception list. Each must be refused.
7. Selection: a wrong count, a missing file and an unknown group. Each must be refused before a build.

Put 6 and 7 in `tests/parallel/check.py` as tests that need no compiler.

## 10. The task `test:flowplan`

It already exists (`mise.toml:628-646`) and is already in `[tasks.test]` `depends`. It must stay exactly:

```toml
[tasks."test:flowplan"]
description = "Verify compiled plans, local execution and replay against the independent workflow runner"
depends = ["noko:raven", "verify:packages"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
sh scripts/verify-design.sh flowplan check
home=$(.raven/raven home)
work="$RAVEN_RUN_DIR"
for mode in $check_modes; do
  odin test odin/flowplan -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$work/$mode"
done
model=odin/flowplan/model.qnt
.raven/raven quint check "$model"
RAVEN_RUNNER=odin/flowplan/replay .raven/raven quint test "$model" safe 1000 60 12345
python -B odin/flowplan/check.py
sh scripts/verify-design.sh flowplan check
'''
```

## 11. Implementation instructions

Work in this order. Line numbers are those of the base commit.

1. `odin/flowplan/git_test.odin:126`: expect `Code.Invalid_Entry` for the push entry. Change nothing else.
2. `odin/flowplan/replay/main.odin:103`: `case .None, .Command, .Kind, .Dynamic_Items: return false`.
   No `#partial`.
3. `odin/runstate/data_step_test.odin:10`: the node becomes `{"id":"n","kind":"literal","text":"hi"}`. Leave every
   assertion.
4. In `odin/flowrun/write_darwin_test.odin` add, with the comment used in
   `odin/connectors/host/output_darwin_test.odin:25-28`:
   ```odin
   // XNU marks a descriptor that carried bytes in the flags GETFL answers, and
   // SETFL cannot clear the mark. Every other bit is compared.
   @(private = "file")
   FD_WAS_WRITTEN :: c.int(0x10000)
   ```
   At 292 compare `second.original &~ FD_WAS_WRITTEN` with `original &~ FD_WAS_WRITTEN`, at 307 `after` in the
   same way.
5. The same constant in `odin/webcli/output_darwin_test.odin` (mask both sides at 191-194) and in
   `odin/connectors/apple/output_darwin_test.odin` (mask only the `GETFL` element inside `borrowed`, not
   `F_GETNOSIGPIPE`). Import `core:c` where it is missing.
6. `odin/sessiondiff/command_test.odin:36`: add `r.plan.versioned = 2` on the next line.
7. `odin/runhost/monitor_release_darwin_test.odin:59`, in `mr_monitored`:
   ```odin
   // Start is committed only at a millisecond after Dispatch, so the clock must move.
   platform := pd_platform(cap, pd_agent_snapshot)
   platform.now_ms, platform.wait_ms = native_now, native_wait
   testing.expect_value(t, execute(req, platform, context.allocator, out), 0) or_return
   ```
8. `odin/cmd/noko/workflow_convert_darwin.odin:668-728`: use the signature of section 5. Delete the local `watch`;
   `watched := mem.Allocator{convert_watch_proc, watch}`. In the leading comment, "All of it belongs to
   watch.backing, which must free as one arena." Replace the lifetime comment by
   `// lifetime: watch is the caller's and outlives this call. Nothing returned keeps the` /
   `// allocator: the results are plain strings and a slice.` In `convert_run_with` start with
   `watch := Convert_Watch{backing = a}` and call `convert_prepare(command, working, &watch)`. It is the only caller.
9. Add the `FULL_FLUSH` block of section 5 to both files. In `odin/runstore/barrier_darwin.odin` `fullsync`:
   ```odin
   result: i32
   when FULL_FLUSH {
   	result = posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(51))
   } else {
   	result = i32(posix.fsync(posix.FD(fd)))
   }
   ```
   In `odin/runhost/fs_darwin.odin:319` the same with `Fullsync_Cmd`, then `if result == 0 {return .None}`.
   Everything after that stays.
10. `tests/runhost_native.py`. Replace `command` by two functions:
    * `build(package, work, mode)`: `["odin", "build", package, "-build-mode:test", "-vet", "-o:MODE",
      "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1", native_tests.STATE_LOG]`, then
      `"-define:NOKO_TEST_FULL_FLUSH=false"` only if the mode is `none` and `check_modes.release()` is false, then
      `-out:WORK/MODE`.
    * `run(work, mode)`: `[WORK/MODE]`.

    `suite` makes the fixture directory as now, calls both with `cwd=fixture`, stops if the build fails, and sends the
    output of the run to a file in `work` through `pool.call(..., stdout=FILE, stderr=subprocess.STDOUT)`. It then
    copies that file to standard output with `pool.line`, and passes code and text to `verdict`.
    `verdict(code, output, names)` calls `native_tests.complete`, then compares the finished names with `names`.
    On a difference it prints the missing and the unexpected names and the job returns 1.
    `source_names(package)` reads `*.odin` and returns `runhost.NAME` for each `@(test)` followed by
    `NAME :: proc`. It must refuse a `@(test)` it cannot pair with a name, and a repeated name. Subtract
    exactly `cut_op_names_cover_every_operation`, `cut_clock_apply_handles_every_binding_state` and
    `cut_origin_before_never_invents_a_start`, and fail if one of them is no longer in the sources. Do not write
    542 into the script; the scan is the expectation.
11. Create `tests/runhost_select.py` with the table of section 8. It scans the group's files with
    `source_names`' parser, checks each file's count, makes a new directory with an empty `.raven` under
    `RAVEN_RUN_DIR`, builds with the flags of step 10 **without** `NOKO_TEST_FULL_FLUSH`, runs with
    `-tests:` and the names, prints the output, and requires `native_tests.controls` and `native_tests.exact`. Exit 2 for a wrong usage or
    group, 1 for a failure. Standard library only.
12. Replace the whole-suite lines, with the fixture lines that serve only them:
    * `launch_profiles.sh:16-18`: `python -B tests/runhost_select.py launch-profiles "$mode" "$work/runhost-$mode"`
    * `model_switch.sh:9-11`: `model-switch`, same output name
    * `durable_plan.sh:30-32`: `durable-plan`, output `"$work/durable-$mode"`
    * `durable_routes.sh:15-17`: `durable-routes`, output `"$work/$mode/runhost"`
    * `verify:answer-cross` in `mise.toml`: `answer-cross`, output `"$work/runhost-cross-$mode"`

    Remove a `package=` line that nothing uses any more. Keep the first line `set -eu`, the `cp` lines, the
    legacy build of `durable_plan.sh`, and every other `run` text in `mise.toml`;
    `tests/cli_verification/check.py` checks them.
13. `odin/runhost/check.py`. `stage_alloc_failure` builds a test binary once and runs exactly
    `runhost.allocation_failure_is_clean`, judged with `native_tests.exact`; it no longer accepts "at least 9".
    Remove the `native-debug` and `native-speed` groups and their names at line 54. State in the module
    comment that `tests/runhost_native.py` owns the suite and runs first in `test:runhost`. All other stages stay.
14. `tests/parallel/check.py` T14 (lines 725-752): write out the new build and run vectors for both release
    values. `NOKO_TEST_FULL_FLUSH=false` must be present for `none` in the default run and absent from both
    modes in the release run. Add controls 6 and 7 of section 9, and one test that no file other than
    `tests/runhost_native.py`, this check and the two Odin files contains `NOKO_TEST_FULL_FLUSH` under `odin`,
    `tests`, `scripts` and `mise.toml`.
15. `docs/migration/noko-parallel-checks.md`: update the table at 187-197 and T14 at 279.
16. Create `odin/flowgraph/tests/workflow_help.golden` from the output of a freshly built `noko workflow --help`. Check
    size and SHA-256 against section 9 and read it against `odin/flowgraph/help.odin` before accepting it. If they differ,
    stop and find out why. The three sites of section 2.7 compare exit 0, these exact bytes and empty stderr.
    Correct section 12 of `docs/migration/noko-help.md`.
17. Update `odin/runhost/tests.md:34-35` to name the owner and the selected test.
18. Run, and report every result as it is: `odin test` of flowplan, runstate, flowrun, sessiondiff, webcli and
    connectors/apple; `odin check odin/cmd/noko -vet` without the convert warning; `verify:parallel-checks`;
    `python -B tests/cli_verification/check.py`; then the gate: `test:runstate`, `test:review-gate`,
    `verify:standalone-profiles`, `verify:session-diff`, `test:runhost`, `verify:check-modes`, `verify:safety`,
    `verify:packages`, `test:flowplan`. After that `test:launch-profiles`, `test:model-switch`,
    `verify:durable-plan`, `verify:durable-routes`, `verify:answer-cross`, `verify:cli-matrix` and `test:flowrun`.
    Run the shared safety check with `--base 56b927ccec2d0e3d469f1a8b02c65494cda612bb` and repair or explain
    findings on changed lines.
19. Do not edit `vendor/`, submodule pins, digest-checked files or Rust files. Delete no tracked file and no
    task. No commits.

## 12. Left open

* **`main.discovery_failures_stop_at_the_entry` fails** at `odin/cmd/noko/documents_host_darwin_test.odin:1531`
  (expected 1 acquired, got 0), with and without step 8. The other 12 tests of the file pass. When the last
  name cannot be copied, `open_leaf_parent` closes the parent itself and returns false, so the
  observer never sees it. The test, from `abe802c`, expects the parent to be handed over and counted. By
  reading there is no leak. Which side should change belongs to the documents slice.
* `tests/window_verification/plan.py:118` still runs the whole runhost suite. Its counts and its missing
  `odin/flowrun/window.odin` belong to `noko-p3-harness`. That slice may also touch the help checks of
  step 16; keep one golden file at the merge.
* The `odin/runstore` suite took 1066 s, presumably for the same reason. It tests the barrier itself, so it
  keeps the real flush here. `launch_profiles.sh` still runs it in full.
* Other compiler messages (`itoa` deprecation, large stack frames) are not touched.
* Not run for this design: the complete mise tasks with the fixes, the new selection script, the planhost check
  with the golden file, and `verify:check-modes` and `verify:safety` on the change.
* Gekko gaps: none. Duplication with Emaki or Bukko: none.
