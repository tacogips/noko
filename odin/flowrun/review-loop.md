REJECTED

# Implementation review (round 2): `odin/flowrun` (`noko workflow run`)

Independent review of the updated `odin/flowrun` and `odin/cmd/noko`
implementation against `odin/flowrun/design.md` (approved SHA-256 `418962ce…`),
`odin/flowrun/design-review.md`, `odin/flowrun/proofs/Flowrun.lean` (approved
SHA-256 `71c6ac4c…`), the Rust reference snapshot
`.raven/noko-flowrun-reference/crates/core`
(`3c7ee3803cbf1a57c79f0bdfd16bedb5c5fa20e7`), the prior `odin/flowrun/review-loop.md`
findings, `odin/flowrun/check.py`, `odin/flowrun/tests/check.py`, and
`.raven/noko-flowrun-check.log`.

## Verdict

`approved: false` — All functional, validation, proof-correspondence,
concurrency, leak, and test-coverage defects from round 1 have been repaired
and verified cleanly, **except** that the required verification report
`odin/flowrun/tests.md` is still missing from the repository (and
`odin/flowrun/implementation.md` still states that nothing has been compiled or
run). One small repair in `odin/flowrun/check.py` so a complete green run
writes `odin/flowrun/tests.md` by default—plus updating `implementation.md` and
tightening the two `kind = None` malformed-trace assertions—will bring all
acceptance criteria to pass.

## Round 1 findings verified resolved

1. **Options after `FILE` (`odin/flowrun/decide.odin:86`, `flowrun_test.odin:658-662`, `tests/check.py:507-523`):**
   - `decide()` now rejects every argument once `have_file` is true.
   - Independently re-tested against `.raven/noko-flowrun/check.tob9ej2p/noko-debug`:
     `workflow run <tmp>/ex.json --max-steps 1` exited `2` with empty stdout
     and stderr `noko: workflow run: usage\n`.
2. **Join target-role validation (`odin/flowrun/plan.odin:889-892`, `flowrun_test.odin:839-859`, `tests/check.py:549-565,591-593`):**
   - The `.Local`/`.Branch` target-role check now executes for all source roles
     (including `.Join`), while preserving valid `join -> ordinary` and
     sequential waves.
   - Independently re-tested against `.raven/noko-flowrun/check.tob9ej2p/noko-debug`:
     `j1 -> local -> w2` exited `1` with empty stdout and stderr
     `noko: workflow run: invalid_plan\n`.
3. **Reusable `run()` typed `Grant` validation and `remaining_ms` upper bound (`odin/flowrun/run.odin:509-517`, `machine.odin:290`, `flowrun_test.odin:368-375,963-1020`):**
   - `run()` validates `executable`, `working_dir`, `home`, and optional `model`
     before allocating `Runner`, sampling the clock, or issuing any effect
     (returns `.Usage`).
   - `remaining_ms()` rejects `budget < 1 || budget > MAX_DEADLINE_MS`, matching
     `Flowrun.lean:remainingU64` unconditionally.
4. **Negative-control log preservation and pristine-before-mutant isolation (`odin/flowrun/check.py:108-121,301-413`, `tests/check.py:394-459`):**
   - `ok()`/`fail()` write unique sequential note/failure logs (`note-001.log`
     through `note-035.log`), never overwriting earlier logs.
   - `replay_once()` records every clean and mutant replay command, output, and
     exit status in `.raven/noko-flowrun/check.tob9ej2p/replay-logs/` (22 files:
     11 clean + 11 mutant), running the pristine trace before every semantic
     and malformed-trace control.
   - `tests/check.py` runs `pristine_run()` before each of the 8 CLI/launch
     oracle mutants and logs `CLEAN` and `MUTANT` lines in
     `cli-debug.workflow-run.log` and `cli-speed.workflow-run.log`.
5. **Acceptance test coverage (`design.md` items 2–6) and package hygiene:**
   - 4096/4097-byte plan texts and agent results, empty/blank/NUL/non-UTF-8
     dynamic results (`raw_reply`), short reads/writes with EINTR/EAGAIN/EPIPE
     (`io_loops.odin` + 196,634-byte delayed-reader CLI pipe test),
     `cleanup_failed` (`map_outcome`), held pipes (`hold_pipes` under timeout
     and SIGINT) with `os.kill(-pid, 0)` process-group liveness checks,
     descriptor stability (`lsof` across repeated CLI runs and in-process
     `open_fd_count()` across 50 start/join + 20 `host_snapshot` cycles),
     post-compile input poisoning, post-settlement completion poisoning,
     `AGENT_WAVE` with `fail_start_at = 2`, cancellation racing completed
     success at reap's boundary, escaped duplicate key (`\u0069d`), exact
     776-byte `tests/serve_help.golden` (verified against `odin/flowapi/route.odin`),
     and `@(private)` on `Raw_Step` and `Raw_Trans` are all in place and passing.

## Verification evidence inspected

- `.raven/noko-flowrun-check.log` (all three commands exited `0`):
  - Native `odin test odin/flowrun -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true`:
    `39 tests` passed in both debug (`native-debug.odin-test.log`) and `-o:speed`
    (`native-speed.odin-test.log`) with zero bad memory or leaks.
  - `mise exec -- python -B odin/flowrun/check.py`: `63 passed, 0 failed, 0 skipped`
    (`summary.log` under `.raven/noko-flowrun/check.tob9ej2p/`), including:
    - Lean proof + axiom audit (`712 declarations, 379 theorems, only propext/Classical.choice/Quot.sound`),
    - approved SHA-256 verification of `design.md` (`418962ce…`) and `proofs/Flowrun.lean` (`71c6ac4c…`),
    - standalone Mach-O Quint `0.35.0` `--backend rust` (`7` directed + `120` random traces, `seed 12345`, invariant `safe`),
    - external ITF replay in debug and `-o:speed` (`leaks=0 bad_frees=0`, positive coverage across all 20 cases in `coverage.json`),
    - `deps.py` confirming `odin/flowrun` depends only on `odin/flowgraph`, `odin/adapter`, and `vendor/miko/*` and forbids `cmd`/`flowapi`/`aicli`/`pdfcli`/`cliargs`,
    - production CLI checks (`1175 checks, 0 failures` in both debug and speed + 8 `tests/workflow_run.py` cases),
    - preserved suites (`flowgraph` 76, `aicli` 571, `pdfcli` 947, plus exact `workflow --help` and `workflow serve --help` goldens).
  - `sh scripts/verify-design.sh flowrun recheck`: exited `0`, all digests OK.
- Scope check: no files outside `odin/flowrun` (and the approved narrow
  `odin/cmd/noko/main.odin` dispatch) were modified; approved design/proof files
  are untouched.

## Blocking findings and required repairs

### 1. Required `odin/flowrun/tests.md` is still missing (`odin/flowrun/check.py:571-583`, `odin/flowrun/implementation.md:49-62`)

- **Contract (`design.md` line 245 & prompt):** *"Keep exact commands, seeds,
  coverage counts, complete log paths and final statuses in tests.md."* *"Keep
  reports in odin/flowrun."*
- **Defect:**
  - `odin/flowrun/tests.md` does not exist (`test -e odin/flowrun/tests.md`
    confirmed missing).
  - `odin/flowrun/check.py:574-582` gates `check.write_tests_md(PKG / "tests.md")`
    behind an opt-in `--write-tests-md` flag (`default=False`), while the
    verification harness runs `mise exec -- python -B odin/flowrun/check.py`
    without `--write-tests-md` (`.raven/noko-flowrun-check.log:10`), so
    `odin/flowrun/tests.md` is never generated during verification.
  - Additionally, `odin/flowrun/implementation.md:49-62` still states *"nothing
    below has been compiled or run"* and lists items already proven in
    `.raven/noko-flowrun-check.log` as *"Known unverified assumptions"*.
- **Repair:**
  1. In `odin/flowrun/check.py:571-583`, write `odin/flowrun/tests.md` **by
     default** whenever a complete green run completes (`code == 0`, i.e., zero
     failures and zero skipped stages). Keep `--write-tests-md` accepted for
     compatibility (and optionally add `--no-write-tests-md` to opt out), and
     update the header text in `write_tests_md()` (`check.py:542`) to match
     `mise exec -- python -B odin/flowrun/check.py`.
  2. Update `odin/flowrun/implementation.md:49-62` to remove the stale
     *"nothing below has been compiled or run"* and *"Known unverified
     assumptions"* prose, referencing `odin/flowrun/tests.md` and
     `.raven/noko-flowrun-check.log` for the verified evidence.

### 2. Minor hardening in malformed-trace negative controls (`odin/flowrun/check.py:399-400`)

- **Contract (`design.md` line 293):** *"Compilation, parsing, missing input,
  unrelated assertion, crash or timeout cannot satisfy a semantic negative
  control."*
- **Observation:** In `stage_replay_negative` (`check.py:394-413`), the
  `empty-run` and `trailing-junk` controls pass `kind = None`, which only
  checks `status == 1` (any exit-1 failure would pass). Their actual logs
  (`green.empty-run.mutant.itf.json.log`, `green.trailing-junk.mutant.itf.json.log`)
  emit `kind BAD_TRACE` and `kind PARSE` respectively.
- **Repair:** In `odin/flowrun/check.py:399-400`, replace `None` with
  `"BAD_TRACE"` for `empty-run` and `"PARSE"` for `trailing-junk` so both
  controls verify the exact rejection kind rather than any exit-1 error.
