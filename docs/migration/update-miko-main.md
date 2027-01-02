# Pin Miko’s offline check-mode update

## Baseline and verdict

Noko `73ce3cfb1b9b70fc855fb9cbf534ad400d215d3c` records the old
mode-160000 entry at `vendor/miko` (the sole row of
`git ls-tree HEAD -- vendor/miko`). The index and clean checkout agree.
`.gitmodules:1–3` already points to the right repository. The fault in
Noko is dependency selection. The old Miko **checks** schedule optimized
work with release unset. There is no evidence of a provider runtime fault
or a failing Noko assertion. In particular, Noko’s `mise.toml:164–181`
uses its own mode selection for the offline process and stream fixtures.
Passing that task alone cannot detect this drift.

Use these constants from the Noko root throughout.

```sh
unset ODIN_CHECK_RELEASE
old=8eaa64a17a0db8cdfc6244ceead06682bd7b374b
new=0eb088d98e0a5f8bd3921345e5ffad4d6bf1dc92
raven=fbc2ff1d6ed7b239a770a9d003f6f9ade0c85839
```

The invariant is that the sealed Noko tree selects exactly the requested
published Miko tree, both checked-out dependencies match their gitlinks,
and ordinary checks select only unoptimized variants. Every existing
consumer, assertion, negative import, proof and mutation control stays in
place. Release retains its additional comparisons and tests.

| Cause at the old Miko revision, relative to vendor/miko | Repair already present in the target | Observable difference |
| --- | --- | --- |
| `mise.toml:49,55,67,79,154,190,243,267,285,296–297,311,321,343,365` hardcodes dual loops, speed commands and a comparison requiring speed output. | New `scripts/check_modes.py:16–55` selects modes. Iterate selected catalog outputs against none, keep debug tests and use extra for additional builds, select matching cursor consumers. Only the release task opts into both. | Inspect the task diff and probe modes, extra and select below. Old helper absent, new default yields none, no extra and debug. |
| `tests/isolated/check.py:44` always runs a second optimized native suite for each driver. | Target line 48 selects the debug/none argument list by default via Miko’s helper. | The driver suites must still run with the sibling absent and reject an injected sibling import. |
| `tests/httpturn/isolated.py:46,49` always builds optimized consumer and native variants. | Target lines 50 and 53 use modes and select respectively. | Only the none consumer and debug/none tests run by default. The allowed-package check and negative process import remain. |

## Focused reproduction and dependency evidence

Complete design probe log in `docs/migration/update-miko-main.md`, this
section. Both shell assertions below produced no output and exited 1 at
baseline. Repeat individually on the sealed commit expecting 0. No old
optimized path needs execution.

```sh
test "$(git rev-parse HEAD:vendor/miko)" = "$new"
test -f vendor/miko/scripts/check_modes.py
```

Local origin is `https://github.com/tacogips/miko.git`. Ancestry and
diff whitespace checks each exited 0 with empty output. The two commits
in order are `13e34615e7236893ee410321cb879e73c4a0a1a8` (mode changes)
and the target (review documents). Both trees pin the same Raven above,
also the nested checkout HEAD. Revalidate before moving the checkout.

```sh
set -eu
test "$(git rev-parse HEAD:vendor/miko)" = "$old"
test "$(git -C vendor/miko rev-parse HEAD)" = "$old"
test -z "$(git -C vendor/miko status --porcelain --ignore-submodules=none)"
test "$(git -C vendor/miko rev-parse refs/remotes/origin/main)" = "$new"
git -C vendor/miko merge-base --is-ancestor "$old" "$new"
git -C vendor/miko log --reverse --oneline "$old..$new"
git -C vendor/miko diff --check "$old" "$new"
git -C vendor/miko diff --raw "$old" "$new"
git -C vendor/miko diff "$old" "$new" -- mise.toml scripts tests
for rev in "$old" "$new"; do
  test "$(git -C vendor/miko rev-parse "$rev:vendor/raven")" = "$raven"
done
test "$(git -C vendor/miko/vendor/raven rev-parse HEAD)" = "$raven"
```

Require precisely 13 regular file changes. Besides the four executable
inputs in the table, there is one AGENTS.md update and implementation.md,
review.md, review-r2.md and tests.md added under each of agent/ and claude/.
No Odin, model, proof, fixture, submodule or other source changes. Stop
on any discrepancy. Never follow a moving branch or fetch.

With release unset, the design probe used `mise exec -- python -B` to
read the target helper with `git -C vendor/miko show "$new:scripts/check_modes.py"`
and pass its bytes to Python with `-I -B -` for each argument vector.
The parent asserted exact stdout and exited 0. Complete output follows.

```text
modes 0 b'none\n'
extra 0 b'\n'
select debug speed 0 b'debug\n'
binary 0 b'none\n'
describe 0 b'1 mode (none)\n'
```

## Implementation and acceptance

Only this design and Noko’s `vendor/miko` gitlink change. After preflight
run `git -C vendor/miko switch --detach "$new"`. Leave the gitlink for
the verification gate to stage and seal. Never edit or commit inside
Miko. Keep Noko’s own Raven independent. Before sealing expect the old
index and new worktree. After sealing require the two baseline assertions
above plus these checks.

```sh
set -eu
git ls-tree HEAD -- vendor/miko
test "$(git rev-parse :vendor/miko)" = "$new"
test "$(git -C vendor/miko rev-parse HEAD)" = "$new"
git -C vendor/miko ls-tree HEAD -- vendor/raven
test "$(git -C vendor/miko rev-parse HEAD:vendor/raven)" = "$raven"
test "$(git -C vendor/miko/vendor/raven rev-parse HEAD)" = "$raven"
git submodule status --recursive -- vendor/miko
test -z "$(git status --porcelain --ignore-submodules=none)"
git diff --raw 73ce3cfb1b9b70fc855fb9cbf534ad400d215d3c HEAD
```

Require mode 160000 at both levels, space-prefixed submodule rows and
only the two scoped paths in the parent diff. Verify the installed helper
from the root in isolation so Python cannot pick up Noko’s different
`select` API.

```sh
unset ODIN_CHECK_RELEASE
mise exec -- python -I -B - <<'PY'
import os, runpy
assert "ODIN_CHECK_RELEASE" not in os.environ
m = runpy.run_path("vendor/miko/scripts/check_modes.py")
assert m["modes"]() == ("none",)
assert m["binary_mode"]() == "none"
assert m["select"]("debug", "speed") == ("debug",)
assert m["select"](["-debug", "-o:none"], ["-o:speed"]) == (["-debug", "-o:none"],)
PY
```

Miko’s standalone offline entry points are `tests/isolated/check.py` and
`tests/httpturn/isolated.py` under vendor/miko. Neither is exposed by
Noko’s task table to `scripts/migration/run_checks.py`, which resolves
only root tasks. This prevents running those optional suites directly
under the required runner policy. Record this limitation. Do not add a
task, invoke a separate suite outside the runner or count the helper
probe as driver execution. The required dependency execution is
`test:miko` with its fake executable and both upstream consumers.

Run the seven gates once together at sealed verification using the
inherited internal roots and runner-managed private HOME and scratch.
Keep it foreground, offline, headless and credential-free. Preserve
shared prerequisites and all checks. Reserve --all for coordinator
integration.

```sh
unset ODIN_CHECK_RELEASE
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 \
  test:miko verify:packages verify:check-modes verify:providers \
  verify:http-models verify:agent-hook-events verify:migration-ledger
```

Record sealed SHA, final runner exit and complete per-task log paths
including shared builds. Require finished passing results for every gate.
Report failures or missing evidence without changing expectations. No
runtime gate was run during design.
