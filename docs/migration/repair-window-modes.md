# Validate the complete focused window command

## Baseline and ownership

On clean HEAD `1e932ed3452683af3857d388ec77dfc99b11dfe5`, with
`ODIN_CHECK_RELEASE` unset, I ran

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:check-modes
```

The runner exited 1, with 0 of 1 passed. The complete log is
`/Users/taco/noko-recovery-20261227-0838.1rUWluyB/raven/r1-repair-window-modes-6f56213a1d502988/checks.3zd671c2/verify-check-modes.log`.
It reports one problem, R3 at `tests/window_verification/run.py:214`.
There was no HTTP models diagnostic in this run.

The defect belongs to the window verification harness. At
`scripts/verify_check_modes.py:336–344` the scanner recognizes an Odin
command in a list even on the right side of a comparison. The three-item
literal has no mode. The actual planner supplies one at
`tests/window_verification/plan.py:63–79`. The comparison itself also leaves
a real gap. At `run.py:205–217`, changing only the optimization argument
preserves the prefix, cwd, selector and report checks and reaches the child.
No product defect follows from R3. Keep the scanner, exemptions, product,
planner and [prior audit evidence](p4audit-harness.md) unchanged.

## Invariant and implementation

For each focused step, launch only from the checkout root with the exact
ordered arguments of the canonical focused flowcore test for that step's
mode. Its phase, output, binary and fresh report must all identify the same
mode. A successful child must still prove execution of exactly the eleven
reviewed cases.

* In `tests/window_verification/run.py:23,212–216`, import the planner's
  `selected` and `test` (alias the latter as `plan_test`). For each mode in
  `selected(None)`, construct
  `plan_test("flowcore", mode, label="window", focused=True)`.
  This uses `plan.py:12–16` and `scripts/check_modes.py:select` for the
  permitted modes. Quick always schedules none, while fanout and combined
  plans can schedule both in release policy (`plan.py:136–157`).
  Match the candidate by exact phase and output, independently of argv.
  Require root cwd and equality of the entire expanded argv with
  `self.expand(candidate.argv)` for that same candidate. Reject no match
  before calling the runner with the existing
  `invalid focused target or selectors` diagnostic. Never derive the expected
  mode from the supplied flag or accept any allowed flag in isolation.
* This binds the executable, verb, relative package, vet, mode, fatal memory
  checks, single thread, ordered names, report and output without permitting
  extra, repeated or reordered arguments. Keep the explicit single-selector
  guard at lines 213–215 and the independent report path and freshness checks
  at lines 206–211. Preserve source uniqueness, child status, transcript,
  exact report membership, duplicate, timing and total checks
  (lines 140–185, 220–221, 257–266), and host coverage.
* In `tests/window_verification/check.py:443–451`, extend
  `test_expanded_focused_selectors`. Retain both selector mutations. Replace
  just the quick step's single `-o:none` with `-o:speed` as data, assert the
  mutation changed argv, and require the same failure and empty Recorder
  calls. Also run this mismatch under simulated both-mode policy to catch
  a validator that only checks mode membership. Before repair the Recorder
  writes a valid report and returns eleven successes, so the expected
  refusal fails by inspection. After repair neither mutant can launch.
* The Recorder tests explicitly supply BOTH even in a default checkout.
  Scope `mock.patch.object(check_modes, "release", return_value=True)` to
  synthetic both-mode executions in `test_execution`,
  `test_every_failure_stops_at_once`, `test_binary_pairs` and the both-mode
  negative case. This exercises real selection with fake children only.
  Keep the default execution under normal policy and retain the independent
  command lists, NAMES, failure indices, producer checks and report mutants.
  Never enable optimized compilation or add a bypass to Executor.

## Verification

The baseline above is the failing static regression. The new rejection
control is a prediction from source, pending implementation. Both window
gates invoke the harness tests (`mise.toml:826,1625`). On the sealed commit,
run the slice once with the inherited internal roots, release variable
unset, private runner HOME and scratch, and offline fixtures only.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:check-modes verify:windows verify:parallel-checks
```

Require exit zero and complete logs for all tasks and dependencies. Record
the commit, final status and log paths. Preserve every proof, replay,
mutation and parallel scheduling control. No duplicate full pre-commit run.
The coordinator owns full integration.
