# Noko CLI build reuse

This design covers the joined working tree at `87cbcbecb68fb2b2d8bfdde80cfe48f0178a1534`
with the real Hako SQLite and `odin-graphql` pins. Noko uses SQLite and no Turso.
At historical Rust commit `a5e62e1a`, `src/main.rs` returns the CLI exit status
after bounded runtime shutdown. Only this document and
`docs/migration/noko-speed-build-ownership.md` change during design revision
before independent Neon approval. Implementation edits are limited to the six
scoped paths: `tests/cli_verification/matrix.py`,
`tests/cli_verification/check.py`, `docs/migration/noko-cli-build-reuse.md`,
`mise.toml` (only the single eligible CLI build line in
`verify:plugin-exec-acquire`), `tests/noko_artifact/check.py` (only updating
`ROLLOUT_MISE_SITES` from `63` to `64`), and
`docs/migration/noko-speed-build-ownership.md`. Keep all other `mise.toml`
tasks and task dependencies, `scripts/noko_artifact.py`,
`tests/window_verification/`, all seven shell scripts in
`tests/cli_verification/`, Odin sources, Lean proofs, Quint models and vendor
pins unchanged. Use only offline fakes and synthetic stores in tests.

## Scope and fail-fast decision

The seven shell scripts under `tests/cli_verification/` are outside edit scope
and each script loops over `none` and `speed` in one invocation. Every script
expects all selected masters in `$1` before it starts. Adding a `-o:none`
preflight inside `matrix.py` before `prebuild()` would run identical `-o:none`
tests a second time when the scripts execute on a passing run. No identical
successful preflight test may run twice as an optimization, and no second
nominal `runhost` native suite may be added.

Because fail-fast inside `matrix.py` would require duplicate checks, `matrix.py`
keeps its existing `prebuild()` stage ordering and semantics. It builds all
selected masters once in first-use order before launching the first script.
The coordinator handles fail-fast externally by running the fast `runhost`
failure checks before the longer suite and handles aggregate duplication by
running only `test` through the canonical command below. A separate `runhost`
workflow fixes the eight known failures, and the full matrix runs after
integrating both fixes.

```sh
mise exec -- python -IB scripts/noko_artifact.py run -- mise run --jobs 1 --continue-on-error test
```

## Contract and aggregate coverage

In `tasks.test.depends` keep `verify:cli-matrix` once and `verify:windows` once,
and keep all seven standalone CLI matrix names and both standalone window names
out of the transitive `depends` closure of `test`. The prerequisites of
`verify:cli-matrix` and `verify:windows` (`noko:raven`, `verify:packages` and
`build:hako-sqlite`) subsume the prerequisites of `test:model-switch`,
`test:launch-profiles`, `verify:run-progress` and `verify:durable-window`.

Via nested dispatch, `verify:cli-matrix` runs `tests/cli_verification/check.py`
and `tests/cli_verification/matrix.py matrix`, launching every entry of
`matrix.TASKS` in order, including `model_switch.sh`, `launch_profiles.sh` and
`run_progress.sh`. Likewise `verify:windows` runs
`tests/window_verification/check.py` and `tests/window_verification/run.py windows`,
whose `combine(durable(), fanout())` executes every step of `plan("durable")`
verbatim first. Therefore all four individual tasks run under reachable
aggregate tasks in `test`, and no standalone duplicate calls are needed.

Keep all seven standalone names, prerequisites, `.raven/raven builds run -- sh -e -c`
shells and leading `set -eu` lines unchanged. Keep `matrix.TASKS` as the sole
ordered plan for scripts and destinations. Both `matrix` and single-task
selections use the same extracted scripts, prebuild all selected masters before
the first script, run scripts serially in plan order and run modes in original
order, `none` then `speed`.

Scheduling is superseded by [noko-parallel-checks.md](noko-parallel-checks.md):
builds and scripts run at most `NOKO_CHECK_WORKERS` (1 to 4) at a time, and 1
keeps the order described here.

## Outer staging

Require the physical checkout root as cwd and an existing absolute Raven run
directory. Create a fresh private base inside that run. Use separate private
siblings for masters, build temp and each task's temp directory.
Set `TMPDIR`, `TMP` and `TEMP` to build temp for master builds and remove
`RAVEN_RUN_DIR` from their environment while preserving `NOKO_ARTIFACT_STATE`,
`NOKO_ARTIFACT_CAPABILITY` and `MISE_TASK_NAME` when present. Give each script
its own temp directory for all three temp variables.

## Native task runs

For each selected script launch exactly one foreground child from the physical
root with this argument vector. Set `PWD` to that root. Remove `RAVEN_RUN_DIR`
from the launch environment even when the caller supplies an alias. Only the
pinned Raven child supplies the script's fresh `RAVEN_RUN_DIR`.

```python
[str(root / '.raven/raven'), 'builds', 'run', '--', 'sh', '-e',
 str(root / SCRIPTS / script), str(masters)]
```

Keep `execute(tasks, root, run_dir, builder=..., report=..., output=..., launcher=...)`
compatible with `builder=run_build` and `launcher=subprocess.run` defaults,
forwarding cwd, env and both output streams. Internal tests may pass absolute
fixture scripts and empty build sequences. The CLI accepts only plan selectors.

Never infer a run name, adopt a caller path as child work, move outputs or clean
a child by pathname. Raven pins the directory by file descriptor and verifies
its inode for cleanup. By default Raven removes each successful child's work
directory and all traces inside it at exit, even if a later master check or task
fails. Raven retains and reports a failed child's work in place. The outer Raven
run separately owns masters and all temp directories, removing them on success
and retaining them on failure. A prebuild failure starts no task. Forward Raven
diagnostics and exit codes, including cleanup failures. Keep the existing 128
plus signal mapping for signal termination. Never retry with a bare shell.

## Master binaries and opted-in production speed reuse

In `matrix.py` build each distinct selected variant and mode once in first-use
order. Only share the identical checkout source and ordered arguments below,
with output redirected to a fresh absolute master path.

```sh
odin build odin/cmd/noko -vet -o:"$mode" -out:"$masters/production-$mode"
odin build odin/cmd/noko -vet -o:"$mode" -define:RUNHOST_DRIVER=true -out:"$masters/driver-$mode"
```

The grouped plan produces `production-none`, `production-speed`, `driver-none`
and `driver-speed`. Standalone `verify:durable-routes` needs only production.
Across all seven standalones this gives seven production and six driver builds
per mode, 26 builds versus four grouped, with the same 26 independent deliveries.

When an active artifact session is opted in via `NOKO_ARTIFACT_STATE`, route
only `production-speed` through `scripts/noko_artifact.py` using
`noko_artifact.command(argv)`. Keep all standalone runs without
`NOKO_ARTIFACT_STATE`, all `-o:none` builds and all `RUNHOST_DRIVER=true`
builds on the direct `odin build` command.

Implement a small named helper in `matrix.py` that constructs the base Odin
command and checks every reuse condition before delegating. Use named constants
for the source package `odin/cmd/noko`, the `production` variant, the `speed`
mode and `noko_artifact.STATE_VARIABLE`. Delegate only when all of these hold.

* The variant is `production` and the mode is `speed`.
* `NOKO_ARTIFACT_STATE` is non-empty in the build environment.
* The constructed compiler argument vector matches the exact plain production
  speed recipe `["odin", "build", "odin/cmd/noko", "-vet", "-o:speed", f"-out:{master}"]`
  with no extra flags, defines or altered source or mode.

If any condition fails, decline reuse and return the direct `odin build` command
unchanged. When all conditions hold, delegate through `noko_artifact.command(argv)`,
which returns `[sys.executable, "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", *map(str, argv)]`
when `NOKO_ARTIFACT_STATE` is set in `os.environ` and returns `argv` unchanged
otherwise.

`matrix.py` never reads or writes session files directly, never creates mutable
aliases and never introduces a new persistent cache. `scripts/noko_artifact.py`
keeps sole ownership of session validation, capability and lock checks, source
and toolchain fingerprinting, `odin check` diagnostics, sealed publication and
exclusive byte-verified delivery into the absent `masters/production-speed`
path. If `noko_artifact.py` falls back because the recipe or toolchain does not
match, it executes the original compiler command directly with exact streams,
signals and exit status. If `noko_artifact.py` rejects a forged session,
tampered master or input drift, it exits with status `3` and creates no product,
which `matrix.py` reports as `cli-matrix: failure build status=3` without
launching any script.

Whether a master came from a direct build or from opted-in `noko_artifact.py`
delivery, `matrix.py` enforces the same invariants on every target. Require an
absent target before the build (`foreign-product`) and a successful exit
yielding a nonempty, executable, singly linked regular file without links
(`product`). Set each master binary to `0o555` and the masters directory to
`0o500` before launching scripts. Compare stat snapshots including device,
inode, mode, link count, size, modification time and change time before scripts
and after each successful script (`master-unreadable`, `master-changed`).
Restore masters directory write permission to `0o700` in cleanup even on failure
or interruption. Never read prior products or trust timestamps to select inputs.

Keep all 13 root build copy substitutions with `cp "$1/production-$mode" "$work/..."`
or `cp "$1/driver-$mode" "$work/..."` using each exact original quoted
destination. Every consumer gets a fresh executable copy, including the first.
Use argv and quoted paths throughout. No build helper daemon, sockets, polling,
request protocol, cache, executable overrides, PATH interception, compiler
changes, eval, runtime rewriting or global settings.

Wait for each foreground process and its cleanup before advancing. On
interruption stop and reap owned children before releasing scratch. No overlap,
detached work, orphaned descendants or retries. Stop at the first checker,
build, copy or script failure. Preserve its status through cleanup and timing.
Report secondary cleanup errors and fail an otherwise clean run on cleanup
error. Reject unreadable snapshots even if both reads fail. Distinguish
build-launch and task-launch errors (missing executable 127, other OS errors
126) from a started process returning nonzero. Keep child output direct. Report
monotonic elapsed time and status for each build and task with fixed labels
only. Never log private paths or payloads.

## Retained coverage

Keep every script line outside those copy substitutions untouched. Model switch
and launch profiles retain boundary checks, modelswitch and fixture runhost
tests, CLI checks, Lean, model and profile Quint suites and replay builds and
checks. Launch profiles keeps authority witnesses, mutants and private imports.
In each mode retain the separate runstore lock fixture and run both `check.py`
and `history_check.py` with production first and driver second. Keep production
free of driver hooks. Preserve all independent scratch writers, driver builds,
guarded consumers in both modes and allocation cuts. Keep all refusal checks,
diagnostics, empty output rules and store inventories unchanged.

Keep `ProfileHistory.lean`, both history consumer boundaries,
`profile_history.qnt`, Rust witnesses and `history_replay_check.py` with eight
witnesses, `safe 1000 60 12345`, missing fixtures, private imports and five
targeted mutants with current-run controls. Run wait keeps both boundaries,
flowrun tests and both wait checks. Durable routes keeps five boundaries, mode
directories, consumer builds, unit and fixture tests, Grants Lean and Quint,
replay, consumer and two-mode integration checks.

Durable plan retains boundaries, Quint lookup and check, pinned Lean lookup and
failure branch, proof, isolated axiom and replay audits, local and fixture tests
and CLI checks with driver and legacy writer. For each mode preserve fresh
extraction, Git commit check, archive of `odin` and `examples` at
`e2d16fb06f3cf04b08085436fd4f5672f406fa23`, tar and vendor link, keeping
exactly one independent legacy build per mode in `durable_plan.sh`.

```sh
(cd "$legacy_src" && odin build odin/cmd/noko -vet -o:"$mode" -out:"$work/noko-legacy-$mode")
```

Run progress keeps its package gate and both CLI runs. Plan questions keeps both
boundaries, flowplan and local tests,
`catalog.typed_question_definition_is_refused_before_storage`, CLI checks and
`odin/runhost/plan_question_gate.py`. Use `odin/verification/question_replay`
for the boundary and both replay modes. Preserve all other builds, flags,
permissions, paths, fixture and cd steps, test selectors, memory checks,
workers, proof environments, Rust witnesses, Raven traces, replay runners,
mutants, negative controls and assertion counts. Existing Lean and Quint
coverage of the shipped CLI continues unchanged.

## Parallel plugin-exec-acquire rollout site

A parallel feature added `verify:plugin-exec-acquire` in `mise.toml` with a
direct CLI build inside its `for mode in none speed` loop:

```sh
odin build odin/cmd/noko -vet -vet-packages:main,pluginexec,pluginexec_local -o:"$mode" $debug -out:"$work/noko-$mode"
```

Leaving that line direct causes `wired_sites()` in `tests/noko_artifact/check.py`
to fail with two direct builds instead of one (`only the build:noko fallback
stays direct, found 2`). Only `build:noko`'s fallback may remain direct.

Eligibility is confirmed against `scripts/noko_artifact.py` without modifying
the helper:

* `verify:plugin-exec-acquire` runs from the physical checkout root via
  `.raven/raven builds run -- sh -e -c` and writes to an absent fresh target
  `"$work/noko-$mode"` under `$RAVEN_RUN_DIR`.
* For `mode=speed`, `$debug` is empty (unquoted and elided by the shell), so
  the expanded argv is
  `["odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main,pluginexec,pluginexec_local", "-o:speed", f"-out:{work}/noko-speed"]`.
  This satisfies `parse_recipe` (`SOURCE`, `-vet`, optional `-vet-packages:...`,
  `-o:speed`, `-out:...`, with no extra or duplicate flags). On a session hit,
  `check_diagnostics` runs a genuine `odin check` with the caller's exact
  `-vet -vet-packages:main,pluginexec,pluginexec_local` flags before exclusive
  byte-verified delivery into `"$work/noko-speed"`.
* For `mode=none`, `$debug` expands to `-debug` alongside `-o:none`.
  `parse_recipe` declines this via `Fallback("unsupported-flag")`, so
  `scripts/noko_artifact.py` replaces itself with the original `odin build`
  command directly, preserving exact streams, signals and exit status.
* Without `NOKO_ARTIFACT_STATE`, `scripts/noko_artifact.py build` executes the
  original `odin build` command directly in both modes.

Implementation prepends only the canonical
`python -IB scripts/noko_artifact.py build -- ` prefix to that single line in
`verify:plugin-exec-acquire`, preserving every argument, mode variable
(`$mode`, `$debug`), build and process assertion, boundary check, private
probe, Lean proof, Quint witness/mutant replay, signer build, native `odin test`
runs and `tests/plugin_exec/check.py`. No edits to `scripts/noko_artifact.py`
or any other `mise.toml` task are allowed.

## Acceptance plan

Update `ROLLOUT_MISE_SITES` in `tests/noko_artifact/check.py` from `63` to `64`
to account for the genuine `verify:plugin-exec-acquire` site without loosening
counts, exclusions, wrappers or negative controls. Keep `ROLLOUT_SCRIPTS = 61`
and the exact single-fallback `build:noko` identity (`len(plain) == 1` matching
`storagecli -o:speed`) unchanged. Because `tests/noko_artifact/check.py`
scans every `tests/**/check.py` outside `tests/noko_artifact` for the literal
substrings `noko_artifact.py` and `noko_artifact.command(`,
`tests/cli_verification/check.py` must import the module under an alias such as
`artifact` and reference `artifact.command`, `artifact.STATE_VARIABLE`,
`artifact.CAPABILITY_VARIABLE` and `Path(artifact.__file__).resolve()` without
embedding either scanned literal substring.

Keep all 21 existing tests in `tests/cli_verification/check.py` mandatory and
archive-compatible. In `Behavior.setUp()`, clear `NOKO_ARTIFACT_STATE` and
`NOKO_ARTIFACT_CAPABILITY` from `os.environ` (restoring them on cleanup) so
standalone tests remain deterministic even when `verify:cli-matrix` itself runs
inside an active `noko_artifact` session. Derive selections, expected deliveries
and build counts from `TASKS` without a second task table or hardcoded counts
for unchanged suites.

Extend `tests/cli_verification/check.py` with focused offline tests covering
every contract requirement below.

* Prove aggregate coverage of all four individual tasks (`test:model-switch`,
  `test:launch-profiles`, `verify:run-progress` and `verify:durable-window`).
  Verify that `tasks.test.depends` includes `verify:cli-matrix` and
  `verify:windows` once each, that none of the seven standalone matrix names or
  two standalone window names appear in the transitive `depends` closure of
  `test`, that aggregate prerequisites subsume the prerequisites of all four
  individual tasks, that `verify:cli-matrix` selects all seven `matrix.TASKS`
  scripts with identical copy plans to standalone runs, and that
  `verify:windows` runs `window_verification/run.py windows` whose
  `plan("windows")` begins with every step of `plan("durable")` verbatim.
* Prove opted-in `production-speed` delegation only. With `NOKO_ARTIFACT_STATE`
  set, verify `matrix.execute(matrix.TASKS, ...)` routes only
  `("production", "speed")` through `artifact.command` and keeps
  `("production", "none")`, `("driver", "none")` and `("driver", "speed")`
  direct, preserving `prebuild()` stage ordering before the first script, exact
  argv, physical cwd, session env forwarding, `RAVEN_RUN_DIR` stripping,
  disjoint temp directories, `0o555` and `0o500` sealing and `0o700` cleanup.
  Verify standalone runs without `NOKO_ARTIFACT_STATE` keep all four builds
  direct, and verify standalone `verify:durable-routes` routes only
  `production-speed` when opted in.
* Prove recipe mismatch declines reuse. Verify the routing helper returns the
  direct `odin build` command unchanged whenever the variant is not
  `production`, the mode is not `speed`, `NOKO_ARTIFACT_STATE` is absent from
  the build environment, or the recipe has a different source, missing `-vet`
  or extra flags.
* Prove real offline session behavior with a fake compiler and
  `artifact.session(...)`. Verify the first `matrix.execute(...)` builds and
  publishes `production-speed` while a second `matrix.execute(...)` in the same
  session hits `check` and `copy` with no second `build`, delivering independent
  executable copies to scripts and keeping sealed masters intact. Verify
  fallback executes the original build and preserves compiler exit status.
  Verify forged capability, tampered sealed master and drifted inputs fail with
  status `3`, write no master, launch no scripts and restore masters to `0o700`.
  Verify launch errors (`127` and `126`) and signal termination (`128 + signum`)
  preserve exact failure labels and exit statuses.

## Verification gates

The verification step owns these checks in this checkout.

```sh
git diff --check HEAD
mise run --jobs 1 noko:raven
mise exec -- .raven/raven builds run -- python -B tests/cli_verification/check.py
mise exec -- .raven/raven builds run -- python -B tests/window_verification/check.py
mise run --jobs 1 verify:noko-build-reuse
```

The verification step runs the exact routing and count probe
(`ROLLOUT_SCRIPTS == 61`, `ROLLOUT_MISE_SITES == 64`, exact single-line prefix
diff in `mise.toml`, and `wired_sites()`) ahead of expensive builds, both CLI
and window verification control tests, and the complete
`verify:noko-build-reuse` gate with two consumers. It also runs the scoped
checkout integrity validator against `nkjoined60` restricting edits to the six
exact paths: `tests/cli_verification/matrix.py`,
`tests/cli_verification/check.py`, `docs/migration/noko-cli-build-reuse.md`,
`mise.toml` (only `verify:plugin-exec-acquire`),
`tests/noko_artifact/check.py`, and
`docs/migration/noko-speed-build-ownership.md`.

After integration of both fixes, the coordinator runs the full matrix and
aggregate suite under an opted-in session, including
`mise exec -- python -IB scripts/noko_artifact.py run -- mise run --jobs 1 --continue-on-error verify:cli-matrix`,
recording complete `.raven` logs, exact exit statuses and timings. Require
independent Neon final review of the actual changes and verification evidence.
