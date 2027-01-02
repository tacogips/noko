# Offline integration scheduling regression

Base `108d8ba867ec5a884d4cd69587214573d2b74f64`. This design and
`scripts/migration/test_run_checks.py` are the entire change. Leave the runner,
coordinator, task definitions, handover and acceptance gates unchanged.

## Failure and verdict

Source-only discovery ran 16 tests. Fifteen passed. Both subtests of
`RunnerTests.test_round_one_dispatch_counts` errored. The complete log is
`.raven/completion/portable-before.log` (unittest exit 1, both Git children
exit 128). At `scripts/migration/test_run_checks.py:300–303` the loop requests
`mise.toml` from `0e1bb7ab` and `7fff30c695603d70633813d55ecbfeac1e9ba495`.
An archive has no repository and a shallow checkout may lack either object.
Line 302 runs before the fake at line 304 can intercept subprocesses. Neither
case reached a dispatch assertion. The test owns this defect. The scheduler
accepts a task table and the fake supplies it directly (lines 90–107).
Keep real integration's clean revision checks intact.

## Fixed workload

Extract the handover reader at lines 295–299, retaining both assertions
(seven lists and 129 distinct roots). Replace the revision loop with one
local representative graph using `graph`. Both revisions gave the same
workload sizes in [the original reconstruction](speed-runner.md#reproduction).
Reference that table in a test comment and label any output as simulated.
The graph represents shared work and phase boundaries, without claiming to
reproduce every historical edge.

* Start with `builds:prepare`. Give `noko:raven-bootstrap`, `build:hako-sqlite`,
  `build:http-tls` and `build:cli` that prerequisite. Make `noko:raven` need
  bootstrap, SQLite and TLS, `verify:packages` need prepare and TLS, and
  `build:noko-check` need prepare, SQLite and TLS.
* Make `verify:verdicts` need `noko:raven`. Give the handover roots shared
  package and noko-check dependencies. Add verdicts to `verify:delegate-agents`
  and `verify:research-mesh`, and CLI to one root. This reaches all eight
  builds and exactly one extra check. Generate 159 distinct zero-padded
  `verify:extra-…` tasks needing a known root and a shared build.
* Exercise the existing one-worker fake through both legacy calls and a fresh
  integration call with the same table and roots. Require all three exits zero.
  Preserve lines 307–321 including equality of coverage and every integrated
  multiplicity equal to one. Assert the known closure dispatches 130 checks
  and eight builds, the full run 289 and eight, the legacy sum 419 and 16,
  and integration 289 and eight with 159 checks and zero builds after the
  barrier. The known snapshot has 131 results because packages also reports.
  Keep the literal timing expectations on observed legacy clock and integrated
  `wallSeconds`. Each check costs 0.25 waiting plus 1.25 executing and each
  build costs 2 (lines 52–88). Thus 419 × 1.5 + 16 × 2 = 660.5 seconds and
  289 × 1.5 + 8 × 2 = 449.5 seconds. Never seed the clock with those totals.

## Current workload

Add a separate discovered case reading the current `mise.toml` tasks with
`tomllib` before patching. Use surviving handover roots as history and require
a nonempty selection. Share the fake comparison with the fixed case, keeping
all numerical workload and time constants confined to the fixed case.

For an independent expectation, walk each task's raw `depends` entries by
first token with a visited set. Let K be the closure of the selected roots
and A the closure of all eligible current roots. Use all test and verify
names except packages, release and the two argument wrappers
(`test:itf`, `test:quint`) as specified at `run_checks.py:31–52`. Include
dependencies regardless of root eligibility. Fail on unresolved edges.

Record the two legacy dispatch lists separately. Compare their counters to
one occurrence per member of K and A respectively. Compare integrated
dispatches to the union of legacy names, exactly once each. Its first |K|
events from `dispatched()` must cover K and its remainder A minus K.
Every prerequisite of a member of K is already in K by closure, so removing
K from the second phase preserves all prerequisites across the barrier
(`run_checks.py:261–266,399–424`). For each legacy list and the combined
integration list require every direct dependency earlier than its consumer,
without ordering independent tasks. Also pass a wrapping mock of the real
`runner.pool.run_jobs` through the fake's pool argument and check each job's
`needs` against its direct check dependencies within that batch
(`run_checks.py:328–330`). This catches lost edges even when serial order
happens to satisfy them. Compare known and final report keys to checks plus
packages when reached in K and K union A respectively. New eligible tasks
and transitive builds then expand the expectation automatically.

## Evidence and verification

The baseline used the following environment and source layout. Repeat with
the edited test, running discovery in both locations. Resolve the interpreter
in the checkout before entering the private environment.

```sh
set -eu
root=$(python3 -B scripts/odin_paths.py)
run=$(mktemp -d "$root/run.XXXXXXXX")
trap 'python3 -B -c "import shutil,sys; shutil.rmtree(sys.argv[1])" "$run"' EXIT
py=$(mise exec -- python -B -c 'import sys; print(sys.executable)')
logs="$PWD/.raven/completion"
export TMPDIR="$run" TMP="$run" TEMP="$run" HOME="$run/home"
unset ODIN_CHECK_RELEASE GIT_DIR GIT_WORK_TREE PYTHONPATH
src="$run/src"
mkdir -p "$HOME" "$src/scripts/migration" "$src/tests/parallel" "$src/docs/migration"
cp scripts/migration/{completion,completion_gate,run_checks,test_run_checks}.py "$src/scripts/migration/"
cp tests/parallel/pool.py "$src/tests/parallel/"
cp docs/migration/handover-2026-12-26.md "$src/docs/migration/"
cp mise.toml "$src/"
discover_runner() {
    rc=0
    "$py" -B -m unittest discover -s scripts/migration -p test_run_checks.py -v >"$1" 2>&1 || rc=$?
    echo "exit=$rc" >>"$1"
    return "$rc"
}
(cd "$src" && export GIT_CEILING_DIRECTORIES="$run" && discover_runner "$logs/portable-source.log")
discover_runner "$logs/portable-checkout.log"
```

Require both complete logs, exit 0, all prior cases and the new current
graph case passing without skips. These are implementation targets.
Only the sealed verify step runs
`mise exec -- python -B scripts/migration/run_checks.py verify:check-modes`.
No real suite or builds during design or implementation.
