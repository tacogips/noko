# Native profile verification tool modes

## Baseline and verdict

On clean commit `24993e5fd60711074fab2d6153cf2a120f04aaac`, the focused run below reported exactly three R3 errors. The task and runner both exited 1. The finished report is `.raven/completion/app-modes-baseline.json`. The complete log is `/Users/taco/noko-recovery-20261227-0838.1rUWluyB/raven/r1-repair-app-modes-5be86824a74cce81/checks.2l7upnuu/verify-check-modes.log`.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/app-modes-baseline.json verify:check-modes
```

All three defects belong to the app verification scripts. At runtime `gate.py:32` binds the shared function to a bare name. The mutant obtains that binding through a dynamically loaded consumer. Both paths select the intended flag, but neither gives the static check a recognizable mode. In `scripts/verify_check_modes.py:112–115,152–162,343–344`, R3 looks for a mode in the command arguments and recognizes the tool call by its literal receiver `check_modes`. R5 also requires the module import in the file using it (315–316, 351–353). This is a deliberate, locally checkable contract. Keep the scanner, controls and exemptions intact. No product or dependency change is warranted.

## Invariant and edits

Every one-off tool build must contain exactly one mode argument obtained directly from `check_modes.tool()`. For the same configuration, the new expression calls the same function in `scripts/check_modes.py:44–46` as the old expression. It returns `-o:none` by default and `-o:speed` for release selection. Invalid settings still fail through `release()` at lines 16–21. These tools build once per invocation. The separate shell mode loop and the choice of clean binaries via `$check_tool` stay unchanged.

Change only these two files after design approval. All lines refer to the baseline.

* In `tests/app_instances/gate.py:31–32`, retain the existing checkout-relative scripts path insertion and replace the function import with `import check_modes`.
* In `tests/app_instances/mutants.py:11–15`, insert `sys.path.insert(0, str(ROOT / "scripts"))` and `import check_modes` before importing the shell helpers. Keep the app_shell path and existing shell imports. This makes resolution independent of the working directory and of incidental path setup by harness.py. Keep the exact-file gate load local to `dropped_create` (50–54). The shell harness loads the mutant table by filename without needing the gate.

| R3 location | Change at the existing argument after `-vet` | Required behavior |
| --- | --- | --- |
| `gate.py:180`, `create_model` | Replace `tool()` with `check_modes.tool()` | Build `tests/app_instances/create_replay` as `create-replay`. Keep the proof guard, Lean proof, Quint check, real traces and replay assertion. |
| `gate.py:655`, `profile_bootstrap_with_faults` | Replace `tool()` with `check_modes.tool()` | Build `tests/app_instances/driver` as `profile-fault-driver` with `-define:LOCALCONFIG_FAULTS=true`. Preserve the allocation sweep and pass both drivers to the bootstrap journey. |
| `mutants.py:59`, `dropped_create` | Replace `gate.tool()` with `check_modes.tool()` | Build the driver as `drop-create-driver` with `-define:SETTINGS_SCREEN_MUTANT=drop_create`. Preserve clean runs on both sides, `profile_bootstrap_reopen` with the box base, exit 1, empty stdout, exact unsupported diagnostic and empty HOME. |

Keep all other argv entries and their order, working directories, `check=True`, test counts, model checks and mutation expectations. No new wrapper, environment switch or mode table.

## Evidence required

R3 is the red-to-green test for each row. Each old spelling produced its own diagnostic above. The unchanged `verify:check-modes` must exit 0 with all controls passing. The app gates provide behavioral coverage. No baseline failure of those gates is claimed.

During implementation use a disposable in-memory Python probe via `mise exec -- python -B -` with a private HOME and scratch directory per AGENTS.md. Leave `ODIN_CHECK_RELEASE` unset. Do not commit probe files.

1. In fresh interpreters load gate.py and mutants.py by absolute filename with their script directory first on the import path. Check each module's `check_modes.__file__` resolves to this checkout's `scripts/check_modes.py`. Separately load `tests/app_shell/harness_test.py` and call its `load("app_instances")` (31–35). Require the expected MUTANTS table and same helper module. Trace loader execution to assert no app_instances/gate.py execution during discovery and no new gate binding in the mutant module or module cache. A cache check alone misses `exec_module`.
2. Inspect the three build lists in the named functions with Python's AST. Require exactly one qualified helper call per list in the indicated slot. Evaluate only that expression in the loaded module globals. Check the default flag, then stub `check_modes.release` to return true within a scoped mock and require the release flag. Compare remaining arguments against the base revision. Never dispatch a build in this probe. The real default-mode runs below must still execute the drivers and controls.

Run the complete slice once at sealed-commit verification, in the inherited offline recovery environment with runner-isolated homes, no visible UI, alerts, live services or credentials.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/app-modes-verify.json verify:check-modes verify:app-instances verify:app-shell
```

Require a finished report for the reviewed commit, zero runner and task exits, and complete log paths for all checks and dependencies. Preserve failures and report any incomplete run. No duplicate full slice before sealing. The coordinator owns `--all` at integration.
