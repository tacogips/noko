# Deliberate faults only on request

Base: 74270211. Slice `noko-controls`. `verify:check-modes` passes with zero R8 findings. Full-suite timing and independent acceptance remain open.

A *fault control* changes our own program, model or proof on purpose and requires the check to
notice. A *refusal test* gives bad input to the unchanged program. This slice moves the first kind
behind a switch. The second kind, and every real test, proof, model and replay, keeps running.

Working material, all in the notes folder `notes/noko-controls/`:

- `groups.md`: every file by group, with its places, part and tasks. `parts.md`: the same by part.
- `check_modes.py`, `check-modes.sh`, `fault_controls.py`, `control_rule.py`, `test_control_rule.py`:
  tested versions of the files that steps 1 to 4 install.
- `round2/`: the corrected rule, helper and test that replace the first versions (section 5.7).
- `worklist.md`: every place that the corrected rule still reports. `later.md`: repeated work that stays.

## 1. What is wrong now

| Fact | Evidence |
|---|---|
| noko has no switch for faults | `scripts/check_modes.py:13` knows only `ODIN_CHECK_RELEASE`; `scripts/check-modes.sh` likewise |
| 760 places in 302 files or tasks build or run a fault on every run | `control_rule.py .`, run on the base commit |
| 243 tasks reached from `test` contain such a place (the brief counted 241) | static search from `[tasks.test]`; 299 tasks are reached |
| `verify:connector-host` takes 309.2 s, about 183 s of it for faults and 27 s for repeats after them | 12 unit, 10 replay, 6 whole noko and 2 Lean faults in `tests/connectorhost/check.py:160-179`, `:188`, `:236`, `:275`; repeats at `:256` and `:293` |
| Shell tasks build faults in plain loops | `mise.toml:495` (`for mutant in principal zerolimit ...`) and 23 more tasks, 5 `gate.sh` files |
| The rule in AGENTS.md is only a request | `AGENTS.md:90-92`; nothing enforces it |

A trial of this design in a scratch copy, same machine, load 12 to 16:

| Script | Faults on | Faults off |
|---|---|---|
| `tests/connectorhost/check.py` | 293.6 s, exit 0 | 76.3 s, exit 0 |
| `tests/workboard/check.py` | 115.5 s, exit 0 | 40.3 s, exit 0 |

The logs are `trial-*.log` in the notes folder. The trial used the scripts directly, without the other steps of their task.
The time of the whole test after this slice is not known. Nothing here proves the 30 minutes.

## 2. Journey

1. A developer runs `mise run verify:workboard`. All real work runs. One line says
   `verify:workboard: 4 fault controls left out; run them with ODIN_CHECK_CONTROLS=1 mise run verify:workboard`.
2. They change a line that a fault replaces. The next ordinary run fails at once, without a
   compiler: `fault control relaxed expiry: 'decide (...)' occurs 0 times in ..., expected 1 times`.
3. They repair the control and run the printed command. Every fault must be detected.
4. They add a new fault without the question. `mise run verify:check-modes` names file, line and
   the place from which the fault is reached.
5. Before a release, `mise run test:release` runs everything. `mise run test:controls` runs the
   suite with faults, without optimized builds.

## 3. Invariants

- **I1** `controls()` is true exactly when `ODIN_CHECK_CONTROLS` is `1` or `release()` is true. Any
  value other than unset, empty or `1`, in either variable, ends with status 2. Both are always read.
- **I2** With controls off no fault is built, run, simulated or proved.
- **I3** With controls off every real test, proof, model, replay and refusal test still runs.
- **I4** With controls on every fault of the base commit still runs and its verdict is unchanged.
- **I5** The text that a fault replaces is checked in every run, with controls on and off.
- **I6** Each call of `wanted` prints one line with the number left out and the command, when off.
- **I7** A new ungated fault fails `verify:check-modes`. There is no list of excused files.
- **I9** A test of a check's own judgements (scripted output, no compiler) runs in every run. It is
  marked `@fault_controls.rehearsal`, and the mark makes every start of a process in it an error.
- **I8** A task that would run nothing but faults fails `verify:check-modes` (rule R9).

## 4. Interfaces

No Odin package, export or import changes. All new code is Python and shell under `scripts/`.
`fault_controls` imports `check_modes`. `control_rule` imports neither. Nothing else imports `control_rule`
except `verify_check_modes.py` and its test.

`scripts/check_modes.py`, added:

```python
CONTROLS = "ODIN_CHECK_CONTROLS"
def controls() -> bool        # I1; exit 2 with "ODIN_CHECK_CONTROLS must be 1, or unset or empty, got '...'"
```

`scripts/check-modes.sh`, added: `check_controls`, `1` or empty, with the same message and status.

`scripts/fault_controls.py`, new:

```python
SOME = 0                                          # count: at least once
class AnchorError(Exception)
def defines(switch, names, *folders) -> list      # rows for -define:SWITCH=name faults
def anchors(table, root=ROOT) -> int              # checks rows, returns their number
def wanted(task, table, root=ROOT) -> bool        # anchors, then controls(), then the line of I6
def adapt(path, before, after) -> None            # edits a private copy for a REAL test, exactly once
def rehearsal(function)                           # decorator, I9
```

A row is `(name, file, text[, count])`. Count is 1 when left out. `file` and `text` may be tuples;
a folder stands for its `*.odin` files without `*_test.odin`. `anchors` reports all problems together:
empty table, duplicate name, unreadable file, empty text, wrong count. `defines` requires the
`#config(SWITCH,` and the literal `"name"` in production code, because a fault that no code reads
would be a silent no-op. It does not require `== "name"`: four switches are read in another way
(`OPERATIONS_SCREEN_MUTANT`, `GITHUB_MUTANT`, `PKGARCHIVE_MUTANT`, `PKGSTORE_MUTANT`).

`scripts/control_rule.py`, new: `problems(root, files, tasks) -> list[str]` with rules R8 and R9.

- **R8** finds faults by what the code does: a string that names a `#config` switch containing
  MUTANT, MUTATION or DEFECT; a use of a module name containing MUTANT; a write of text that was read
  from an `.odin`, `.qnt` or `.lean` file and changed or given a new theorem; in shell, such a define or
  a `sed` into a file named mutant, broken or false. The place must be inside an `if`, conditional
  expression or comprehension filter, or behind an early exit, that asks `fault_controls.wanted(...)`
  or `check_modes.controls()`, or tests a name that holds the answer. A function passes the duty to
  all its callers, also in other files. A table is found by its use, not only by its name: a module
  table from which the rows of `defines`, `wanted` or `anchors` are made is a fault table. A function
  marked `@fault_controls.rehearsal` needs no question. In shell only `if [ -n "$check_controls" ]; then` counts.
- **R9** requires one command in each `test:` and `verify:` body that is neither guarded nor a script
  named after mutants, mutations or controls.
- `adapt` in a file or function named after a mutant, mutation, control, fault or defect is a violation.

## 5. Edits

The 311 files the rule or the shared runner covers and four more that need a hand edit:

| Group | Files | Places | Edit |
|---|---|---|---|
| S suites of `run_suite` | 10 | 2 | one gate in `run_suite` |
| A scripts that only run faults | 44 | 112 | one early return |
| B children that are given fault binaries | 18 | 31 | one gate around the fault loop |
| C check file, `-define` faults | 88 | 201 | one question, guarded blocks |
| D check file, edited copies | 44 | 70 | one question with text rows, guarded blocks |
| H check file, both kinds | 78 | 307 | C and D together |
| F `mise.toml` steps | 24 | 30 | one shell guard |
| G `gate.sh` files | 5 | 7 | one shell guard |
| X by hand | 4 | not seen | section 5.5 |

### 5.1 The edit of each group

**C, D, H.** Ask once, near the start of `main` and before the first compiler. Then guard each block.
This is the trial edit of `tests/connectorhost/check.py`:

```python
import fault_controls  # noqa: E402
...
    names = dict.fromkeys([*UNIT_CONTROLS, *REPLAY_CONTROLS])
    faults = fault_controls.wanted("verify:connector-host", [
        ("relaxed expiry", "odin/connectors/host/proofs/Admission.lean", "decide (r.now < s.grant.expiry)"),
        ("broken proof", "odin/connectors/host/proofs/Admission.lean", "theorem permits_sound"),
        *fault_controls.defines("HOST_MUTANT", names, "odin/connectors/host")])
...
    if faults:
        for mutant, tests in UNIT_CONTROLS.items():
            ...
```

- Build the rows from the table the check already has. Never type the names a second time.
- Keep the old exactly-once assertion at the edit. The row repeats it earlier, it does not replace it.
- A run of the clean program that only follows a fault (`*-final`, `*-restored`, `lean-final`) is a
  repeat: guard it with the faults. The first clean run always stays outside.
- Bool and integer switches have no name literal. Their row is `(name, file, "#config(SWITCH,")`.
- A flat script without `main` asks at module level and uses the same `if faults:`.
- Where a fault list feeds a pool, filter the list: `names = ["", *(MUTANTS if faults else ())]`.
- Summaries that print or assert a number of killed mutants do so only inside the guard.

**A.** After argument checks and the script's own self tests, before the first build:

```python
    if not fault_controls.wanted("verify:calendar", ROWS):
        return            # a flat script: sys.exit(0)
```

Lines in `mise.toml` that call these scripts do not change: `tests/app_shell/harness_test.py:684` and
`tests/test_completion/check.py:402-447` assert them. `tests/apple_read/mutation.py:controls` takes
the task and rows as two new arguments and holds the gate for both Apple scripts.

**S.** `tests/command_steps/mutations.py:run_suite`, after the log line and before `run_controls`:

```python
    rows = [(f"{name} {n}", file, old) for name, edits, *_ in map(edits_of, controls)
            for n, (file, old, _new) in enumerate(edits)]
    if not fault_controls.wanted("verify:" + suite.replace("_", "-"), rows):
        sys.exit(0)
```

These rows were checked against the base commit: all ten suites pass, 134 rows for 128 controls.

**B with F or G.** The parent guards its builds, the child guards its loop, and both ask the same switch:

```sh
if [ -n "$check_controls" ]; then
for mutant in lastarrival strict future zero premature stale grant; do
  odin build odin/sessionview/activityreplay $check_plain ... -define:ACTIVITY_MUTANT="$mutant" ...
done
fi
```

```python
faults = fault_controls.wanted("verify:session-activity", fault_controls.defines(
    "ACTIVITY_MUTANT", [row[0] for row in MUTANTS], "odin/sessionview"))
for mutant, name, field in MUTANTS if faults else ():
```

The child's clean replays and its changed-expectation test stay outside. A shell body without
`. scripts/check-modes.sh` gets that line. Where no Python child judges the fault, add its rows to a
`wanted` call in the check script that the same task already starts, so that I5 and I6 hold there too.

### 5.2 Names of tasks

The first argument of `wanted` is the task that `groups.md` names. Where a script serves several
tasks, the parent passes its task as an argument. Where the list says "no task found", find the caller
first. A file that no task of `test` reaches still gets the gate, with the command that runs it.

### 5.3 Edits that are no faults

Eleven files marked ADAPT change a private copy so that a real test can observe or run it. These
edits must run always. Replace the read, count and write by `fault_controls.adapt(path, old, new)`:

- `odin/runstore/replay_stage.py` (`SWITCH`; `ARM` is a fault), `odin/loopviews/check.py:123` (copy the
  proof, then `adapt` its `end LoopViews` line; the vectors are true statements)
- `tests/research_mesh/policy_checks.py:95`, `tests/web_fetch/strategies.py:402`, `tests/http_models/check.py:149`,
  `tests/public_workflow/check.py:49`, `tests/home_assistant/check.py` (`patch`), `tests/workflow_calls/cancel_trace.py:106`
- `tests/rerun_evidence/processes.py:1024,1031`: split the observer from the faulty half into its own function
- `tests/serve_selection/check.py:484`: build the trapped copy with `adapt`; only the `drop` branch is a fault
- `tests/native_raven/dependency.py:108`: `adapt` the import, then append the test file

If a tool-generated text is written whole (regular expression in `policy_checks.py` and
`serve_selection`), compute the old and new text first and hand both to `adapt`.

### 5.4 Real tests inside fault scripts

Thirteen scripts marked KEEP must not return early. Guard only the fault loop and its final repeat:

| Script | Stays in every run |
|---|---|
| `tests/launch_values/controls.py` | driver build, stale fences, recovery, expiry and pin cases, `launch-values-original-*` |
| `odin/pdfwrite/tests/mutants.py` | `clean_replay` of the witnesses |
| `tests/nodecatalog/mutants.py` | `full_replay` of all traces, `boundaries` |
| `tests/research_mesh/mutations.py` | clean unit tests, `proof_and_replay`, `native_checks` |
| `tests/web_fetch/mutants.py` | both observations on the clean driver |
| `tests/plugin_catalog/mutants.py` | `admission_controls` |
| `tests/notion_write/mutants.py` | the clean checkpoint matrix |
| `tests/turn_proposals/mutations.py` | the `*-clean` runs |
| `odin/agentquota/tests/replay_controls.py`, `odin/flowplan/tests/replay_controls.py` | one clean build and replay before the loop |
| `odin/runstore/tests/mutations.py` | its `controls()` self test and the clean phase of each case |
| `tests/google_docs/write_mutants.py` | `walk_control` and the stubs |
| `tests/cli_package/mutations.py` | the clean copy |

### 5.5 By hand and readers of fault evidence

The rule does not see these. Each needs the edit named here:

- `tests/home_assistant/check.py:545-553`: guard the `patch`, `build_cli` and `private_tool` of the service mutant.
- `tests/stage3_quint_connect.py`: guard the builds with `COUNTER_CAP` and `KEEP_EXPIRED`. The edited generated
  file and the bad model files are refusal tests.
- `tests/negative.py`: guard the altered `counter.qnt`. All altered traces and the `sorry` proof are bad input to Raven and stay.
- `tests/records/check.py`: the `MUTANT_LOG` arguments are optional already. Its callers pass them only inside the guard.
- `tests/provider_transport/gate/run.py`: pass the existing `--baseline-only` to `replay.py` when faults are off,
  and guard the false proof, false invariant and removed close guard.
- `tests/provider_transport/gate/evidence.py`: with faults off `replay_report` expects only the part `baseline` and no
  `mutants`, and refuses a report that has them. `damaged_reports` omits the `survived` and
  `uncontrolled` copies. `evidence_test.py` tests both states.
- `tests/hook_intake/proofs/check.py:253-279`, `tests/workflow_convert/check.py:385`, `tests/documentcli/check.py`: the final
  "a mutant did not run" and summary checks go inside the guard.
- `tests/parallel/check.py` and the `noko_builds` of `tests/documentcli/check.py`: the edit below.

- `tests/noko_simulation.py:26,123` (part 2, with `odin/flowapi/check.py`): add `'fault_controls.py'` to both lists of
  copied helpers. The test copies `odin/flowapi/check.py`, which will import it. That check calls `wanted` only after
  it has started its managed run, because the copy has no sources to check. In general, a test that copies a
  gated script together with `check_modes.py` also copies `fault_controls.py`.

**`tests/parallel/check.py`** reads what `tests/documentcli/check.py:249` builds, so both change together.
`parts.md` lists both in part 4, so that one person makes both edits.

- `noko_builds`: `for define in CLI_CONTROLS if check_modes.controls() else ():`.
- `test_t14_wiring` (`:781`) compares that list with builds written by hand. Today it patches only
  `ODIN_CHECK_RELEASE` and always expects the two fault builds (`:823-829`). It gets three states, always
  patches both variables, and expects the fault builds only inside the guard:

  ```python
        for controls, release, faults, modes, tool in (
            ("", "", False, ("none",), "-o:none"),
            ("1", "", True, ("none",), "-o:none"),
            ("", "1", True, ("none", "speed"), "-o:speed"),
        ):
            with self.subTest(controls=controls, release=release), mock.patch.dict(
                    os.environ, {"ODIN_CHECK_CONTROLS": controls, "ODIN_CHECK_RELEASE": release}):
                self.assertIs(check_modes.controls(), faults)
                ...
                if check_modes.controls():
                    builds += [  # the two fault builds, unchanged
  ```

- `test_mutants_are_rejected` (`:1033`) asks first. The comprehension stands inside the call: R8 reports a use of
  `MUTANTS` in a separate `rows = ...` before it.

  ```python
        if not fault_controls.wanted("verify:parallel-checks", [
                (f"{label} {n}", str(self.SOURCES[file].relative_to(ROOT)), old)
                for label, (file, edits, _) in MUTANTS.items() for n, (old, _) in enumerate(edits)]):
            return
  ```

Never gate a test with `unittest.skipUnless` or another decorator. It skips the method before `wanted`
checks the anchors and prints the line, which breaks I5 and I6, and R8 would accept it.

These edits were tried in a scratch copy. The wiring test passed with all four pairs of the two variables,
set to `1` or empty. With faults off the mutant test printed `12 fault controls left out`, and it failed on a changed
line of `pool.py`. R8 no longer named the file. With faults on, M3 and M4 failed there on the unchanged
program, because Raven refuses the linked `.raven` of a scratch copy. Their test passes in the checkout.
The implementer runs `verify:parallel-checks` there with faults on.

Unit tests of the fault drivers (`harness_test.py`, `adapters_test.py`, `verdicts_test.py` and the like)
run always. Where one calls a gated function, it sets `ODIN_CHECK_CONTROLS=1` for that call.
A test that compares a list of builds with and without faults pins both variables in every state.

### 5.6 Repeated work

Only the repeats that follow a fault go (5.1). Everything else is in `later.md`: whole noko builds
(Raven cannot share a build with `-vet-packages:`), test binaries that differ only in names, Quint
and Lean outside `raven verify`, and private worker counts. None is both small and safe here.

### 5.7 Judgement tests and clean lists (correction after round 1)

The first design said that unit tests of the fault drivers always run, but its R8 accepted this only
for methods of `unittest.TestCase`. About 20 check files test their judgements in plain functions that
read the fault table, so R8 refused them. Five tables were renamed to get past it. That hides the
table from the rule, and the rule now finds such tables. There are three cases:

1. **Judgement test.** The function feeds scripted output or a recorder to the verdict code. Mark it
   `@fault_controls.rehearsal`. It stays outside the guard. If one function judges and also starts a
   process, split it. The mark is refused at run time where a process starts, so it is no excuse list.
2. **Clean run that took its names from the fault table.** The real test gets its own list
   (`CLEAN = (...)`), and the clean loop reads only that. Inside the guard, require that every name
   the faults need is in it. The set of clean runs must equal that of the base commit.
3. **Text.** A summary that counts faults stands inside the guard. The ordinary summary names none.

`json.dumps` of a changed trace is bad input and no fault. R8 no longer reports it. An imported module
is looked up in the folder of the importing file and below it, so equal file names do not mix.
A function defined inside another function hides a module function of the same name.

## 6. Tasks and rules

```toml
[tasks."verify:check-modes"]
description = "Check that only the release run compiles optimized code and that deliberate faults run only on request: the helpers in both forms, every check command, every fault, and planted bad files"
run = [
  "python -B tests/check_modes/test_control_rule.py",
  "python -B scripts/verify_check_modes.py",
]

[tasks."test:controls"]
description = "Run the whole suite and every deliberate fault, without optimized builds"
env = { ODIN_CHECK_CONTROLS = "1" }
run = "mise run test"
```

`test:release` keeps its lines; its description becomes "Run the whole suite in both compile modes,
with every deliberate fault". `verify:check-modes` stays in `[tasks.test] depends` (`mise.toml:56`).

`scripts/verify_check_modes.py`:

- `tracked_files(endings=(".py", ".sh", "mise.toml"))` takes its endings; `main` adds
  `control_rule.problems(ROOT, tracked_files((".py", ".sh", ".odin")), mise["tasks"])`.
- R5 (`:489`) gets `controls`: `check_(release|controls|modes|flags|tool|plain|noko)`. Without it a shell body that
  forgets `. scripts/check-modes.sh` passes R8 and R5, and without `set -u` it skips its faults even with
  `ODIN_CHECK_CONTROLS=1` (I4). `BAD` gets
  `"r5_controls.sh": 'if [ -n "$check_controls" ]; then\n  true\nfi\n'` and `BAD_EXPECTED` gets
  `("r5_controls.sh", "R5")`. Tried: the old pattern misses the planted file, the new one reports it, and no
  other planted file changes.
- `helper_contract` also runs the nine pairs of section 9 in both forms.
- `task_problems`: `test` must not reach `test:controls`; `test:controls` sets exactly
  `ODIN_CHECK_CONTROLS = "1"`; no other task and no `[env]` sets that variable.
- The docstring names R8 and R9. It takes 21 s with them, 5 s of it for R8 and R9.

`scripts/migration/run_checks.py:47` also leaves out `test:controls`, or the runner would start the
whole test inside itself. `scripts/migration/test_run_checks.py:358,469` get the new name.

`AGENTS.md`: after line 23 add:

> Injected faults prove that a check can fail. An ordinary run leaves them out and says so. Run the
> task with `ODIN_CHECK_CONTROLS=1` when you changed that check, its model or a line that its
> controls replace. Run `mise run test:controls` (or `test:release`, which includes it) before a
> release. Never delete a control. Gate them with `scripts/fault_controls.py`. Tests that refuse bad
> input always run. `mise run verify:check-modes` enforces this.

In "Time budget" remove the item at lines 90 to 92 and the repeated items at lines 100 to 110.

## 7. Ownership and failure

The switch has no state. Each process reads the environment; children inherit it. `wanted` opens
files for reading only. `adapt` writes only the private copy it is given, and its caller owns and
removes that copy. Temporary folders keep their present owners.

| Failure | Result |
|---|---|
| Bad value in either variable | status 2 before any work, same text in both forms |
| Stale, doubled or missing anchor | `AnchorError` with all rows; the check fails in every run |
| Empty fault table | `AnchorError`, so an emptied table cannot pass as "0 left out" |
| Parent builds no fault but child expects it | the child fails on the missing binary; both read one variable |
| Ungated fault, or a task with faults only | `verify:check-modes` fails (R8, R9) |

No Odin code changes, so there is no new allocation, thread or callback.

## 8. Lean and Quint

Nothing new. The switch is a pure function of two variables with nine input pairs, all tested.
Existing models, proofs, bounds and replays keep their inputs and their evidence keys.

## 9. Acceptance

Expected values below are written by hand, not taken from the program.

1. Truth table, Python and shell. Pairs (controls, release): `('', '')` false; `('', 1)`, `(1, '')`,
   `(1, 1)` true; `(0, '')`, `(0, 1)`, `(0, 0)`, `('', 0)`, `(1, 0)` status 2. Also `true`, `11` and `" 1"` status 2.
2. Anchors on the text `ab ab b`: `ab` occurs 2 times, `b` 3, `zz` 0. Count 2, 3 and `SOME` pass for
   the first two; the default 1 for `ab`, `SOME` for `zz`, an empty text, a negative count, an empty
   table, a doubled name and a missing file fail.
3. `defines` refuses a name that occurs only in a `*_test.odin` file.
4. A stale anchor fails with controls off. The notice has the exact text of section 2.
5. Planted files: 11 ungated Python forms and 4 shell forms are each reported, 10 good forms are not.
   They include a wrong branch, a place after the guarded block, `controls() or True`, one unguarded
   caller out of two, and a caller in another file.
   The planted `r5_controls.sh` of section 6, which does not source the helper, is reported as R5.
6. `verify:check-modes` passes on the tree with no excused file for R8 or R9.
7. For four tasks of different kinds, time the task before and after, then run it with
   `ODIN_CHECK_CONTROLS=1` and compare the list of detected faults with the base commit:

   | Task | Kind | Faults to detect |
   |---|---|---|
   | `verify:connector-host` | C/H, whole noko | 12 unit, 10 replay, 6 noko, 2 Lean. Before: 309.2 s |
   | `verify:workboard` | C, with shrinking | 4 unit, 4 replay with minimized traces |
   | `verify:root-result` | A, edited copies | every row of `MUTANTS` |
   | `verify:session-activity` | F and B | 7 |

8. Rehearsal: each way to start a process fails, also when it is caught or runs in a thread, and has no
   effect. A failed judgement and a returned value fail. A process after the rehearsal starts normally.
9. Planted: a renamed table in `defines` and in rows is reported, a rehearsal and a JSON trace are not,
   another decorator is no excuse, and an equal module name in another folder is not followed.

**Mutation controls** of the new code. They are planted by hand in a scratch copy, one at a time, and the named test must fail:

- M1 `controls()` returns only `_flag(CONTROLS)`: test 1, pair `('', 1)`.
- M2 `wanted` calls `anchors` only when controls are on: test 4.
- M3 `SOME` accepts zero: test 2, `zz`. The first prototype had this fault and the test found it.
- M4 the rule stops at the first function and ignores callers: test 5, `one_caller`.
- M5 the shell rule keeps its guard open after `else`: test 5, `else`.
- M6 R5 without `controls`: test 5, `r5_controls.sh`.
- M7 any decorator counts as the mark: test 9, `other_mark`.
- M8 tables are found by name only: test 9, `renamed_table`.
- M9 `_watch` records but does not raise: test 8, the file that must not exist.
- M10 the wrapper ignores refused starts: test 8, the caught start.

The independent gate runs `verify:packages`, `verify:connector-host`, `verify:workboard`,
`test:flowgraph`, then `verify:check-modes`.

## 10. Steps

Part 0, one person, first:

1. Apply the notes copies of `check_modes.py` and `check-modes.sh` to `scripts/`. They differ from the
   base only by section 4.
2. Add `scripts/fault_controls.py` and `scripts/control_rule.py` from `round2/`, unchanged.
3. Add `tests/check_modes/test_control_rule.py` from `round2/`. Run it: 13 tests.
4. Extend `scripts/verify_check_modes.py`, `scripts/migration/run_checks.py` and its test as in section 6. Add
   `test:controls` and the new texts to `mise.toml`.
5. Gate the shared runners: `tests/command_steps/mutations.py`, `tests/apple_read/mutation.py`,
   `tests/google_docs/mutants.py`. Note the time of the four tasks of section 9 before any other edit.

Then parts 1 to 7 at the same time. They share no file; `parts.md` has the lists:

| Part | Content | Files | Places |
|---|---|---|---|
| 1 | `mise.toml` steps, `gate.sh` files, their children | 48 | 68 |
| 2 | `odin/a*` to `odin/p*` | 32 | 71 |
| 3 | `odin/r*` to `odin/w*` | 24 | 51 |
| 4 to 7 | `tests/`, by folder name | 53, 55, 50, 50 | 148, 139, 132, 146 |

6. In each file: read all of it, find the clean runs, apply the edit of its group, treat KEEP and ADAPT
   files as in 5.3 and 5.4, and section 5.5 where it names the file.
7. After each file run `python3 -B scripts/control_rule.py .` and look for its name. Compile the
   script with `python3 -B -m py_compile`. Run unit tests of a changed script.
8. Run each changed script's anchors once: the first lines of its task with controls off are enough.

Part 8, one person, last:

9. Edit `AGENTS.md`. Run `mise run verify:check-modes`; it must pass without excuses.
10. Run acceptance tests 1 through 9 and planted controls M1 through M10 from section 9. Run `verify:parallel-checks` with faults off and on. Record results, timings and detected faults in the report.
11. Name what did not run: every other changed task with controls on, and the whole test.

## 11. Left open

- The first independent gate found 389 places in 124 files. The corrected R8 rule found 407 in 132
  at the start of round 2 and reported zero after the worklist was resolved.
- No production Odin file changes. The operator marked this slice as maintenance, so the gate
  does not ask for one.
- The focused runtime results, including dependency failures, are recorded in `implementation.md`
  in the slice notes. `test:controls` must run before the next release.
- The whole test after this slice is not measured, so the 30 minutes stay unproved.
- A rehearsal may write a changed copy. It returns nothing, but a later step could still find the file by
  its path. Review looks at each new mark.
- R8 is a static search. It misses faults made of constant strings passed through a local helper, and
  defines whose name has none of the three words (5.5 lists the known ones). `adapt` can be misused
  under a harmless name; review has to look at each new call.
- R8 accepts a gate by name. It does not prove that the rows of `wanted` are the faults in the block, nor
  that a place behind a bare `controls()` has its rows in some `wanted` call. Review checks both.
- Work in `later.md`.

## 12. Gekko gaps

None. No primitive is missing and nothing here belongs in Gekko.

Duplicated code: `check_modes.py` exists in noko, Emaki, Gekko, Raven, Miko, Neko, Soko and odin-epub, and
`fault_controls.py` in Emaki, Gekko and Raven, in different versions (the four of Miko, Neko, Soko and
odin-epub are equal). noko adds its own because vendor code must not change here and it needs
`defines`, `adapt` and folders. Bukko is not below `vendor/` and was not compared. Raven is the natural
single owner: all of them depend on it already. That is a later slice in Raven.
