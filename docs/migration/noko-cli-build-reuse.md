# Noko CLI build reuse

Transfer target and required HEAD are `227bcc6a8a4d8250037103ebedfc208de806c970`.
Only this document changes before independent Neon design approval.
Then limit Sonnet repairs to this document, `tests/cli_verification/` and
the designated mise entries below. Preserve the supplied extraction,
dependencies, workflows, product, profiles, fixtures, proofs and all gates.
Use only offline fakes and synthetic stores.

## Contract

In `tasks.test.depends` keep `verify:cli-matrix` once in place of the first
selected name and keep the other six out. Preserve every other
entry in order, all aggregate bodies, window tasks and unrelated definitions.

Keep all seven standalone names and prerequisites. The matrix uses their
union of `noko:raven`, `verify:packages` and `build:hako-sqlite`.
Launch profiles alone omits SQLite. Keep `.raven/raven builds run -- sh -e -c`
and leading `set -eu`. Run `python -B tests/cli_verification/check.py` first
in the matrix. Invoke `python -B tests/cli_verification/matrix.py` with
`matrix` or one known task name. Reject other selections.

Keep `matrix.TASKS` as the sole ordered plan for scripts and destinations.
Both entry points use the same extracted scripts, each starting with
`set -eu`. The only execution order change is to prebuild the selected
root binaries together before the first script, even for a single task.
Run scripts serially in plan order and modes in original order, none then speed.

## Outer staging

Require the physical checkout root as cwd and an existing absolute Raven run
directory. Create a fresh private base inside that run. Use separate private
siblings for masters, build temp and each task's temp directory.
Set `TMPDIR`, `TMP` and `TEMP` to build temp for master builds and remove
`RAVEN_RUN_DIR` from their environment. Give each script its own temp directory
for all three variables.

## Native task runs

For each selected script launch exactly one foreground child from the physical
root with this argument vector. Set `PWD` to that root. Remove `RAVEN_RUN_DIR`
from the launch environment even when the caller supplies an alias. Only the
pinned Raven child supplies the script's fresh `RAVEN_RUN_DIR`.

```python
[str(root / '.raven/raven'), 'builds', 'run', '--', 'sh', '-e',
 str(root / SCRIPTS / script), str(masters)]
```

Keep `execute(tasks, root, run_dir, builder=..., report=..., output=...)`
compatible. Append an optional launcher defaulting to `subprocess.run`, with
cwd, env and both output streams forwarded. Internal tests may pass absolute
fixture scripts and empty build sequences. The CLI accepts only plan selectors.

Never infer a run name, adopt
a caller path as child work, move outputs or clean a child by pathname.
Raven pins the directory by file descriptor and verifies its inode for cleanup.
A rename could capture a replacement directory or fail across filesystems.
By default Raven removes each successful child's work directory and all traces
inside it at exit, even if a later master check or task fails. Raven retains and
reports a failed child's work in place. The outer Raven run separately owns
masters and all temp directories, removing them on success and retaining them
on failure. A prebuild failure starts no task. Forward Raven diagnostics and
exit codes, including cleanup failures. Keep the existing 128 plus signal
mapping for signal termination. Never retry with a bare shell.

## Master binaries

In `matrix.py` build each distinct selected variant and mode once in first-use
order. Only share the identical checkout source and ordered arguments below,
with output redirected to a fresh absolute master path.

```sh
odin build odin/cmd/noko -vet -o:"$mode" -out:"$masters/production-$mode"
odin build odin/cmd/noko -vet -o:"$mode" -define:RUNHOST_DRIVER=true -out:"$masters/driver-$mode"
```

The group produces `production-none`, `production-speed`, `driver-none` and
`driver-speed`. Standalone durable routes needs only production. Across all
standalones this gives seven production and six driver builds per mode,
26 builds versus four grouped, with the same 26 independent deliveries.

Require absent targets and successful builds yielding nonempty regular
executables without links. Set binaries to `0o555` and their directory to
`0o500` before use. For accidental changes compare simple stat snapshots
including size, mode and change time after each script before continuing.
Restore directory write permission in cleanup even on failure. Never read
prior products or trust timestamps to select inputs.

Keep the 13 root build substitutions with `cp "$1/production-$mode" "$work/..."` or
`cp "$1/driver-$mode" "$work/..."` using each exact original quoted destination.
Every consumer gets a fresh executable copy, including the first. Use argv
and quoted paths throughout. No build helper process, sockets, polling,
request protocol, cache, executable overrides,
PATH interception, compiler changes, eval, runtime rewriting or global settings.

Wait for each foreground process and its cleanup before advancing. On
interruption stop and reap owned children before releasing scratch. No
overlap, detached work, orphaned descendants or retries. Stop at the first
checker, build, copy or script failure. Preserve its status through cleanup
and timing. Report secondary cleanup errors and fail an otherwise clean run
on cleanup error. Reject unreadable snapshots even if both reads fail.
Distinguish build-launch and task-launch errors (missing 127, other OS
errors 126) from a started process returning nonzero.
Keep child output direct. Report monotonic elapsed time and status for each
build and task with fixed labels only. Never log private paths or payloads.

## Retained coverage

Keep every script line outside those substitutions. Model switch and launch
profiles retain boundary checks, modelswitch and fixture runhost tests,
CLI checks, Lean, model and profile Quint suites and replay builds and checks.
Launch profiles keeps authority witnesses, mutants and private imports.
In each mode retain the separate runstore lock fixture and run both
`check.py` and `history_check.py` with production first and driver second.
Keep production free of driver hooks. Preserve all independent scratch
writers, driver builds, guarded consumers in both modes and allocation cuts.
Sonnet 5.6 remains current. Allow 5.5 only for read-only terminal profile
status and resume replay. Match writer output even without providers.
Keep all refusal checks for set and exact retry, cancellation, invalid
grants and bindings, damaged history and receipts, live, busy, pending,
expired and plan records. Preserve exact diagnostics, empty output where
required, store inventories, no repair, no new authority and no launches.

Keep `ProfileHistory.lean`, both history consumer boundaries,
`profile_history.qnt`, Rust witnesses and `history_replay_check.py` with
eight witnesses, safe 1000 60 12345, missing fixtures, private imports and
five targeted mutants with current-run controls. Run wait keeps
both boundaries, flowrun tests and both wait checks. Durable routes keeps
five boundaries, mode directories, consumer builds, unit and fixture tests,
Grants Lean and Quint, replay, consumer and two-mode integration checks.

Durable plan retains boundaries, Quint lookup and check, pinned Lean lookup
and failure branch, proof, isolated axiom and replay audits, local and fixture
tests and CLI checks with driver and legacy writer. For each mode preserve
fresh extraction, Git commit check, archive of odin and examples at
`e2d16fb06f3cf04b08085436fd4f5672f406fa23`, tar and vendor link. Keep exactly
one independent invocation per mode in `durable_plan.sh`.

```sh
(cd "$legacy_src" && odin build odin/cmd/noko -vet -o:"$mode" -out:"$work/noko-legacy-$mode")
```

Run progress keeps its package gate and both CLI runs. Plan questions keeps
both boundaries, flowplan and local tests,
`catalog.typed_question_definition_is_refused_before_storage`, CLI checks and
`odin/runhost/plan_question_gate.py`. Use `odin/verification/question_replay`
for the boundary and both replay modes. Keep Lean mutation and restoration,
directed and random traces, mutant observations and private symbol refusals.
Preserve all other builds, flags, permissions, paths, fixture and
cd steps, test selectors, memory checks, workers, proof environments, Rust
witnesses, Raven traces, replay runners, mutants, negative controls and
assertion counts. Leave existing checks and proof contracts untouched.

## Acceptance plan

Keep all 21 current tests mandatory and archive-compatible. Derive selections, expected
deliveries and build counts from `TASKS` by comparing the union of pairs
with the sum across standalone selections. No Git baseline, frozen hashes,
whole-body reconstruction or second task table.

* Check TOML selectors, shells, prerequisites, aggregate substitution and
  checker order. Check actual copy operands against planned destinations for
  both modes and the pinned legacy source, cd and build arguments separately.
* Use a recording builder and injected launcher for the exact grouped plan
  and each standalone in paths with spaces. Assert full ordered Odin and
  Raven argv, one launch per script after prebuild, physical cwd, output
  forwarding and no inherited run variable in either environment. Check
  all three temp variables agree per launch and stay disjoint across tasks,
  build temp, masters and work. Repeat with stale products present.
* Have the launcher run disposable shells with fresh opaque fixture directories.
  Inspect real copy results before fixture cleanup for exact names, contents,
  executable modes and independent files. Change one copy in isolation.
  Check failed work remains untouched. Use no Raven naming rules or relocated
  output assumptions. Verify real scratch placement separately below.
* Require detection of wrong flags, mode, source or destination, missing or
  duplicate calls, changed legacy cd, missing output and damaged masters.
  Force build, copy, launcher and child failures, including a missing executable,
  a signal and a distinct nonzero Raven return. Check the first status survives and
  later success sentinels never run. Synthetic checks establish behavior only.
* Keep `test_launch_failures_and_forwarded_statuses`. For missing shell and
  real absent Raven require the final two reports in order,
  `cli-matrix: failure task-launch status=127` then
  `cli-matrix: task one status=127 seconds=N.N` with one decimal place.
  Require no script execution or later task. Keep single-launch checks for
  forwarded 73 and SIGTERM mapped to 143. Check external output and exit
  status as well as internal reports.

After implementation the coordinator runs the supplied gates once with pinned
tools in this checkout. Run `git diff --check HEAD` and the supplied TOML
and scope comparison against the exact HEAD above. Independently compare each original
TOML run body line by line with its script. Require equal line counts and
exact equality except for the 13 derived copy substitutions, preserving
variant and destination. In plan order require 21, 46, 12, 27, 41, 8 and 15
lines respectively, 157 unchanged lines and 13 copies executed twice.
This one-time comparison plus identical script
selection establishes command coverage for both paths.

Then run `mise exec -- python -B tests/cli_verification/check.py` and
`mise run --jobs 1 noko:raven`. With pinned Raven run the supplied outer
`builds run -- python -IB` probe using the
default launcher and two absolute script entries with no builds. Require two
receipts from unmodified `odin/runhost/scratch.py` checks. Each `active_run()`
must be fresh, distinct from the outer run and the other child, and parent
its own `fixture_cwd()`. Require an existing masters directory and distinct
task temps separate from work and masters. Verify both child directories
are gone on return. This establishes placement only.

Require `mise run --jobs 1 verify:cli-matrix` for release. A missing Raven,
successful probe or partial run cannot satisfy this gate. Review the complete
real log for four shared builds, all seven successful task timings in order,
both modes, unchanged assertion counts and both independent legacy builds.
Require zero final exits and complete logs under `.raven` with paths and
timings for every gate. Missing output, skipped cases, timeouts, orphaned
work or partial success leave acceptance open. Require independent Neon
final review of the actual changes and evidence.
For separate standalone reproduction use `mise run --jobs 1 NAME` for each
plan entry. Distinguish observed results from plan equivalence. Neon reviews
coverage, failure masking, task behavior and isolation of source, arguments
and products.
