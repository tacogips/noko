# Select the healthy task replay by the last configured mode

## Failure and ownership

On clean base `cbe14e32e48da0d6880bed230b7c63e154a91712`, a focused
`mise exec -- python -B` probe called
`scripts.verify_check_modes.scan_tree(Path.cwd(), ["tests/task_command/replay/latest_record.py"])`
and exited with `int(bool(scan.problems))`. Exit 1, one R2 finding at line 32.
The complete log is
`/Users/taco/noko-recovery-20261227-0838.1rUWluyB/slices/r1-repair-task-modes/.raven/completion/task-modes-baseline.log`.
The supplied snapshot-race result was on a different commit. This local
probe reproduces the finding without claiming a full gate run.

The mutation harness duplicates the mode policy in a conditional expression
that embeds `replay-speed`. The filename is correct today, but the suffix
violates R2 in `docs/migration/noko-check-modes.md:499`.
`scripts/verify_check_modes.py:76–77,329–333,354–368` recognizes the suffix
and propagates a release guard into an `ast.If` body. A ternary is an
`ast.IfExp`, so its string is outside that guard and outside a helper call.
The scanner correctly reports a harness defect. No product failure follows
from this diagnostic. Keep the scanner, exemptions and controls intact.

## Change and invariant

Besides this design, change only `tests/task_command/replay/latest_record.py:32`.
Use the existing import and replace the assignment with

```python
    replay = work / f"replay-{check_modes.last()}"
```

The healthy executable must be the final **task** replay built in the same
work directory. `tests/task_command/check.py:162–168` builds `replay-{mode}`
in selection order. Lines 254–262 pass `work / "process"` to the child,
and `tests/task_command/process.py:1529–1534` passes its resolved parent to
`check`. The separate `run-replay-{mode}` binaries at check.py:213–219
serve a different model.

For the same configuration, `check_modes.last() == check_modes.select(("none", "speed"))[-1]`
by `scripts/check_modes.py:16–21,29–41,54–56`. Default selection retains
only `none`, giving `replay-none`. Release retains both in order, giving
`replay-speed`. Both helpers use the same validation. The baseline probe
confirmed both label pairs by mocking only `release()`. Keep the missing-file
failure at line 33, with no fallback, discovery or rebuild. Leave the mutant
on `check_modes.tool()` at line 80.

## Evidence required

During implementation, run this in-memory probe from the checkout root
with ODIN_CHECK_RELEASE unset. It intercepts the actual path before any
file lookup, witness generation or compilation. The extra label checks that
the consumer follows the helper even when the old branch would happen to
give the right filename.

```sh
mise exec -- python -B - <<'PY'
import os, sys
from unittest.mock import patch
sys.path.insert(0, "tests/task_command/replay")
import latest_record as target
m = target.check_modes
assert m.VARIABLE not in os.environ
class Stop(Exception):
    pass
class Work:
    def __truediv__(self, name):
        raise Stop(name)
def selected():
    try:
        target.check(Work())
    except Stop as e:
        return e.args[0]
    raise AssertionError("missing replay selection")
for release, expected in [(False, "replay-none"), (True, "replay-speed")]:
    with patch.object(m, "release", return_value=release):
        assert selected() == expected == f"replay-{m.select(('none', 'speed'))[-1]}"
with patch.object(m, "last", return_value="probe"):
    assert selected() == "replay-probe"
PY
```

The final assertion would fail before the edit and must pass after it.
Capture probe output and final exit in a complete log under `.raven`.
Run the sealed slice once in verify, with private scratch and HOME for
program runs, default modes only and the inherited recovery roots.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:check-modes verify:task-command-parity
```

Require a finished clean report for the sealed commit, runner and task
exits zero, and complete log paths. R2 must disappear while all clean and
faulty scanner controls still discriminate. Preserve the full parity gate,
including proofs, directed and seeded replay, fence, lease and selector
mutations, and both process suites.

In particular, `odin/taskcommand/completion.odin:205–209` selects the newest
matching gate. A later rejection must invalidate the earlier clearance.
Keep `latest_record.py:34–93` and its logs for the unique
`init → appendRejected → accept` witness. Require all 13 healthy columns
to match Quint, ending at needsDecision version 3, zero writes and
Completion_Unmet. The scratch forward traversal must retain clearance at
step 1 and succeed at version 4 with one write at step 2, matching every
predicted column. Keep successful exits, empty replay stderr and unchanged
production bytes. A missing binary or a crash cannot count as a killed mutant.
Reserve `--all` for coordinator integration.
