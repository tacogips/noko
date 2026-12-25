# Noko suite repair

Design for slice `noko-suite-repair`, base ff61b650. This is maintenance: repair the checks of `[tasks.test]` that fail, each at its cause. Line numbers refer to the base.

## Status

The first attempt applied sections 3 and 5 and repairs W1 to W4, and was merged with `noko-custom-models` (Miko 8eaa64a). The second attempt added section 10. The full inventory has not been completed. The operator runs it, so this slice does not claim that every task of the suite passes. Exit codes are in `notes/noko-suite-repair/implementation.md`, section "Final state".

The confirmed repairs exist as a patch in the slice notes, `notes/noko-suite-repair/candidate.patch` (32 files, SHA-256 `fe8defb4…e8112`). It passes `git apply --check` on the base. It was built and tested in a scratch copy. Sections 3 and 5 explain every hunk, so the patch can be reviewed or written again from this document.

## 1. Method, journey and rules

Journey: a developer on a clean checkout runs one task of the suite and gets a result that describes the product, wherever the checkout is.

- **R1** A repair changes the cause. No check, trace, theorem, mutant, task or dependency is deleted, skipped, retried or loosened.
- **R2** An expected value changes only with evidence from outside the code under test: a design, a proof, a documented contract or a hand calculation.
- **R3** For each failure the notes say whether the product or the test was wrong.
- **R4** A command that refuses private data below a directory others can write is right. The fixture moves to a private place. The command does not change.
- **R5** A result counts only for the sources it ran on.
- **R6** Do not edit `vendor/`, `odin/profilemodels`, the model checks in `odin/adapter` or `tests/model_discovery`. The slice `noko-custom-models` owns the last three.

## 2. Current state

`[tasks.test]` has 221 direct dependencies and 229 with the indirect ones.

Seen on the untouched checkout:

| Check | Result |
| --- | --- |
| `builds:prepare`, `noko:raven-bootstrap`, `noko:raven`, `build:http-tls`, `build:hako-sqlite`, `verify:packages`, `test:cliargs`, `test:adapter` | exit 0 |
| import closure of `odin/runhost` | contains `vendor/raven/quint-odin`, which `verify:prompt-turns` and `verify:prompt-route` forbid |
| import closure of `odin/workflowdescription` with `--forbid-tests-under odin` | exit 1, lists test sources |
| build of `tests/standalone_profiles/replay` | does not compile, `Http_Turn` is not handled |
| vet of `odin/runhost` | warning at `session_maintenance_darwin.odin:434` |

The other failures below were seen in the scratch copy, where each repair exposed the next failure.

From the brief's list, two were already fixed at this base, according to the notes of the earlier slices: the CoreFoundation link of `test:flowplan` and the old model name in `verify:catalog-durable`. The notes of `noko-full-access` also record a passing `verify:durable-routes`. I did not run that task again. `[tasks.test]` reaches it through `verify:cli-matrix`.

## 3. Known failures, causes and repairs

### Product defects

**P1. Test files are compiled into the product.** An `*_test.odin` file without `#+test` belongs to every build that imports its package. `odin/httpgrant/replay_test.odin` imports the Raven replay library, so `odin/runhost` and the `noko` command depend on it. `odin/flowplan` tests also load `../../examples/workflows/fanout.json`, which breaks the mutant copy of `verify:single-node-execution`.
Repair: `#+test` as the first line of 15 files: `odin/httpgrant/{httpgrant_test,replay_test}.odin`, the 11 `odin/flowplan/*_test.odin`, `odin/agentaccess/agentaccess_test.odin` and `odin/workflowdescription/describe_test.odin`.
Affects `verify:prompt-turns`, `verify:prompt-route`, `verify:single-node-execution`, `verify:workflow-description`.

**P2. Debug output in a command.** `odin/workflowdescription/describe.odin:158` and `:162` print `DBG summary` and `DBG node` to stderr. Commit d9df452 left them there.
Repair: remove the two prints and keep the `return .Invalid`.

**P3. A lost hand-back reported as success.** `commit_promotion` (`odin/research/store/store_darwin.odin:510`) uses `INSERT OR IGNORE INTO links`. The hand-back key `research-promote:THREAD:TASK` is unique. When two boards give the same task ID for one thread, SQLite ignores the second link, and the command still deletes the intent and marks the receipt done. `noko-research-threads.md:116` requires that one transaction records link, hand-back and receipt.
Repair: after the insert and before the delete, select the row by owner, thread, title, task ID and hand-back key. If it is absent, return `.Conflict`. The transaction then rolls back and the intent stays. The key format and the schema do not change.
Affects `verify:research-threads`.

**P4. Allocator that outlives its arena.** `odin/runhost/session_maintenance_darwin.odin:434` stores an allocator of a local arena in `m.a`.
Repair: `defer m.a = {}` directly after the assignment. Deferred statements run in reverse, so it is cleared before the arena is destroyed.

### Stale tests and harnesses

| ID | File | Why the test was wrong | Repair |
| --- | --- | --- | --- |
| T1 | `tests/standalone_profiles/replay/main.odin` | `Route` has `Http_Turn` (`odin/flowrun/run.odin:62`) | `case .Http_Turn: return "http-turn"` in `route_name` |
| T2 | `odin/planhost/check.py:311` | `flowrun` now imports more packages than the mutant copy holds | add `agentpolicy`, `httpgrant`, `httpturns`, `turnprofile` |
| T3 | `odin/workflowdescription/describe_test.odin` | The fixture starts with an agent, but `odin/flowplan/design.md:55` admits only a literal or fail as entry. The output now names the access level, as `noko-full-access.md:381` specifies | literal entry `l` before the agent. Expected structure has that node and `"agentSandbox": "danger-full-access"` |
| T4 | `tests/workflow_description/check.py` | Five stale points, listed below | see below |
| T5 | `tests/nodecatalog/check.py:301` | The query `ail` is a literal substring of the built-in ID `fail`, and the catalog searches IDs by substring | expect `["fail"]`. Add the query `mai` with an empty result, which keeps the check that package names are not searched |
| T6 | `tests/node_catalog/check.py` | `node install` is a third guard (`odin/cmd/noko/main.odin:302`, `noko-legacy-plugin-exec-acquire.md:106`) | expect the three guards in order |
| T7 | `odin/configadmin/configadmin_test.odin:49` | It listed `1:10:0:0:0:0:0:1:01:0` as bad. By the contract at the top of `record.odin` this is the canonical form of an empty record | use three really bad forms: one field short, one field long, bad final field. Assert that encoding an empty record gives exactly the canonical text and that it is accepted |
| T8 | `tests/httpgrant/host_check.py`, `adapter_fixture` | The adapter tests need more fixtures than it builds | build the pi and cursor fixtures and the entry traces as `scripts/check-noko.sh:83-97` does. Pass `NOKO_PI_ROOT`, `NOKO_CURSOR_ROOT` and `NOKO_ENTRY_TRACES` |
| T9 | `tests/prompt_route/consumer/main.odin:35` | It expected a turn of 1 ms. `deadline_ms` is a duration, and `turnMs` in `odin/runhost/proofs/PromptTurns.lean` gives min(2 − 0, 300000) = 2 | expect 2 |
| T10 | `tests/research/gate.py` | Its fixtures sit below the volume root, which is group writable | use `private_scratch` (section 4) |
| T11 | `tests/research/seed/main.odin:86` | `tp.Create` now has several fields (`odin/topics/types.odin:158`) | `tp.Create{title = name}` |
| T12 | `tests/callstep/check.py` | The `routed` fixture starts with an agent, as in T3 | literal step `a`, then agent step `b` |
| T13 | `tests/callstep/check.py:189,313,319,340` | It reads the last row by run ID, but an earlier phase uses the explicit ID 900. The product had recorded run 77 as failed, correctly | new `Fixture.row(run)`, which finds exactly one row with that ID |
| T14 | `mise.toml:2657` in `verify:prompt-turns` | It forbids `agentpolicy` anywhere in the closure of `runprogress`. `noko-workflow-http-grants.md:25` puts `agentpolicy` below `httpgrant` and `httpgrant` below `flowrun`, which `runprogress` must import. The rule in `noko-prompt-authorized-turns.md:269` and `noko-prompt-route.md:181` is about direct imports | see below |
| T15 | `tests/prompt_route/check.py:66` | One 600 s limit covers every subprocess, including the single-thread `-o:speed` build of `noko`. On the loaded machine that build was cut off at 600 s after all earlier stages had passed | give compile steps 1800 s, the limit about 18 other harnesses use. Test processes keep 600 s |

T4 in detail:

1. The import probe expects `is not exported by 'wd'`, because Odin prints the import alias.
2. The package has 7 tests, so the count is `Finished 7 tests`.
3. The layout copy also needs `definitioncli`, `definitionretention` and `workflowcli`.
4. `status --run-id 7 --store R` has its options in the wrong order. `odin/runhost/design.md:29` fixes the order, so the check now requires exit 2 and stderr exactly `noko: workflow status: usage` plus newline, in both places.
5. `bot.json` gets a literal entry, and job fixtures move to `private_scratch`.

T15 changes how long a compiler may run, not what the check accepts. A hung compiler still ends the task. The reviewer should judge this one explicitly against R1.

T14 replaces that one line. The first command is the exact direct-import test that `verify:prompt-route` already has (`mise.toml:2736`). It is stricter than the old rule about direct imports. The second keeps the other bans and adds `odin/runstore`:

```sh
test "$(sed -n 's/^import [a-z0-9_ ]*"\(\.\.[^"]*\)"$/\1/p' $(ls odin/runprogress/*.odin | grep -v '_test\.odin') | sort -u | tr '\n' ' ')" = "../flowrun ../recovery ../runstate "
python -B "$deps" odin/runprogress --require odin/flowrun --forbid odin/runhost --forbid odin/runstore --forbid odin/cmd
```

## 4. Boundaries, API and ownership

No public Odin API and no package boundary changes. The new test helper is `tests/private_scratch.py`:

- `unsafe_ancestor(path) -> Path | None` returns the first ancestor with a foreign owner, or one that group or others can write.
- `private_scratch(preferred) -> Path` creates a new directory with mode 0700. It uses `preferred` if that is private. Otherwise it uses the root that `scripts/odin_paths.py` gives below `getconf DARWIN_USER_TEMP_DIR`. It ends the harness with a message if neither is private.

The helper owns only the directory it made and removes only that one at exit. Binaries, logs and traces stay in the Raven run directory. About 17 harnesses already use the same location with their own code. Leave those alone.

`direct_run` and `callstep` got `receipt store refused` when their scratch was below the volume root. If the inventory shows this for a task, change its harness to pass a `private_scratch` directory for fixtures.

No Lean or Quint work is needed. P3 adds a check inside an existing transaction, and T9 brings a test in line with an existing proof.

`notes/noko-suite-repair/boundary_sweep.py` runs every literal `deps.py` command of `mise.toml` in one go. Run it from the checkout with `mise exec -- python -B`. It took about 4 minutes and gives early notice of stale boundaries like T14. It skips commands with shell variables, and those inside other scripts.

## 5. The task `verify:packages`

The task exists (`mise.toml:244`), and many tasks depend on it, but it is not in `[tasks.test].depends` (`mise.toml:51`). Add it there. Keep its `depends` and its six commands and append four:

```toml
[tasks."verify:packages"]
depends = ["builds:prepare"]
run = [
  "python .agents/skills/odin-package-design/scripts/deps.py vendor/miko/agent --forbid vendor/miko/claude --forbid vendor/miko/codex",
  "python .agents/skills/odin-package-design/scripts/deps.py odin/cliargs --forbid vendor/miko --forbid odin/adapter",
  "python .agents/skills/odin-package-design/scripts/deps.py odin/adapter --require vendor/miko/agent --forbid odin/cliargs",
  "python .agents/skills/odin-package-design/scripts/deps.py odin/storage --forbid vendor --forbid odin/cmd --forbid odin/adapter --forbid odin/runhost",
  "python .agents/skills/odin-package-design/scripts/deps.py odin/storagecli --require odin/storage --forbid vendor --forbid odin/cmd --forbid odin/adapter --forbid odin/runhost",
  "python .agents/skills/odin-package-design/scripts/deps.py odin/cmd/noko-storage --require odin/storage --require vendor/soko/odin/objectfs --forbid odin/storagecli --forbid odin/adapter --forbid odin/runhost",
  "python .agents/skills/odin-package-design/scripts/deps.py odin/httpgrant --require odin/agentpolicy --forbid vendor/raven --forbid-tests-under odin/httpgrant",
  "python .agents/skills/odin-package-design/scripts/deps.py odin/runhost --require odin/flowrun --forbid odin/cmd --forbid vendor/raven",
  "python .agents/skills/odin-package-design/scripts/deps.py odin/workflowdescription --require odin/flowplan --forbid vendor --forbid-tests-under odin",
  "python .agents/skills/odin-package-design/scripts/deps.py odin/cmd/noko --require odin/runhost --forbid vendor/raven",
]
```

The four new commands exit 0 with the patch. On the base, the `odin/runhost` and `odin/workflowdescription` rules fail. The list of `[tasks.test]` then has 222 entries. `tests/cli_verification/check.py` and `tests/window_verification/check.py` read `mise.toml`. Both pass with the change.

## 6. Acceptance

Expected values come from the evidence in section 3. The final tree needs:

1. The gate tasks: `build:noko`, `test:planhost`, `test:flowplan`, `verify:standalone-profiles`, `verify:single-node-execution`, `verify:node-catalog`, `verify:workflow-description`, `verify:catalog-durable`, `verify:prompt-turns`, `verify:prompt-route`, `verify:packages`.
2. The other affected tasks: `verify:research-threads`, `verify:configuration-admin`, `verify:direct-run`, `verify:single-step`, `verify:workflow-http`, `verify:windows`, `verify:cli-matrix`.
3. The inventory of section 7 with `remaining 0`.

Mutation controls. Apply each one in a scratch copy, see it fail for the stated reason, and restore it:

| Control | Expected failure |
| --- | --- |
| M1: remove `#+test` from `odin/httpgrant/replay_test.odin` | `verify:packages` names `vendor/raven` |
| M2: remove the new select from `commit_promotion` | `handback_is_recorded` (`tests/research/check.py:613`) reports a success without a recorded hand-back |
| M3: expect 1 again in the prompt-route consumer | the consumer reports `gate` |
| M4: remove `agentpolicy` from the planhost copy | the unmutated copy does not build |

All four were seen to fail in the scratch copy. M1 ran as the `odin/httpgrant` and `odin/runhost` commands of the task. M4 ran as `odin check` on a copy of the listed packages: exit 0 with `agentpolicy`, and `Path does not exist: ../agentpolicy` without it. M2 and M3 are the states before the repair. Repeat all four on the final tree.

### What has run on the repaired scratch copy

Whole tasks, started with `mise run --force --skip-deps`:

| Task | Result |
| --- | --- |
| `test:planhost` | exit 0, 811 s |
| `test:flowplan` | exit 0, 155 s |
| `verify:standalone-profiles` | exit 0, 982 s |
| `verify:single-node-execution` | exit 0, 853 s |
| `verify:node-catalog` | exit 0, 757 s |
| `verify:workflow-description` | exit 0, 683 s |
| `verify:prompt-turns` | exit 0, 862 s |
| `verify:prompt-route` | exit 0, 708 s, with T15 |
| `verify:catalog-durable` | exit 0, 1169 s |
| `verify:research-threads` | exit 0, 967 s |

The logs are in `notes/noko-suite-repair/scratch-logs`. I edited other files of the scratch copy while some of these ran. They are good evidence for the repairs, but they do not replace a run on the final tree.

Parts of tasks, run with an unoptimised `noko` in both binary slots:

- `verify:single-step`: `tests/callstep/check.py`, 80 run IDs
- `verify:direct-run`: acceptance, 71 run IDs
- `verify:configuration-admin`: acceptance 408 checks, 5 unit tests
- `verify:workflow-http`: the 153 adapter tests with the added fixtures
- `verify:windows`: 16 tests of `tests/window_verification/check.py`
- `tests/cli_verification/check.py`: all tests
- all 236 literal `deps.py` commands of `mise.toml`

Not run by me: `build:noko` as a task, `verify:cli-matrix`, the optimised half and the remaining stages of the tasks in this second list, and the rest of the inventory.

## 7. Inventory

`inventory.py` is in the run directory beside `make.py`:

```sh
python3 -B "$RUN/inventory.py" "$PWD" "$NOTES/inventory" --workers 2 --budget 480
```

- Repeat it until it prints `remaining 0`. It runs each task once per source digest and never retries. A change outside `docs` makes a new digest, so finish the known repairs first.
- `BLOCKED`, `STOPPED` and `TIMEOUT` are not passes.
- `--budget` only stops new tasks from starting. Two full tasks took 811 s and 982 s here, so a command with a short limit kills them. Keep the handle of a long command and wait for its end.
- The results directory already has rows for the base tree. They do not count for the final tree.
- `odin/instances/patch_check.py` and `tests/native_parity/builds.py` also use 600 s and mention a `noko` speed build. If one of them is cut off and the log shows that the compile step was the cause, apply T15 there and record it.
- Many tasks build `noko` with `-o:speed`, which took 4 to over 10 minutes on this loaded machine. `python -IB scripts/noko_artifact.py run -- COMMAND` shares that build inside one run at the places that support it. I have not tried it around the inventory. Try it with two tasks first, and drop it if anything differs.

For each failure:

1. Read the whole log and find the first failing command.
2. Decide between product and test with evidence from a design, a proof or a contract.
3. Repair the cause, then run the failing stage, then the whole task.
4. Add a row to the notes: task, cause, product or test, evidence, commands and exit codes.
5. If the cause is in `vendor/` or in files of the parallel slice, record it and leave it.

### Tasks not to run

A keyword search of the task texts found no dependency that activates a visible window or needs a live provider. The web and mesh tasks appear to use loopback only. This was a search, not an audit of every script. If a task does take focus or leave the machine, stop it, list it as not run with the reason, and go on.

`[tasks.test]` also has `run` commands of its own. They are not dependencies, so the inventory does not cover them. List them as not run unless they are run separately.

## 8. Implementation instructions

1. Check `git status --short`. Only this document may be listed.
2. Run `git apply --check` and then `git apply` with `candidate.patch`. Compare every hunk with sections 3 and 5. If the hash differs or it does not apply, make the changes by hand from those sections.
3. Check `mise.toml`: four new commands in `verify:packages`, that task in `[tasks.test].depends`, the T14 lines, and nothing else changed.
4. Run `mise run --jobs 2 verify:packages`, then the gate tasks, then the other affected tasks in section 6. Repair what fails with the procedure in section 7.
5. Run M1 to M4 in a scratch copy below `$TMPDIR` and record the output.
6. Run the inventory until `remaining 0`, repairing failures as you go.
7. When the sources no longer change, make sure that every task has a row for the final digest.
8. Write `implementation.md` in the notes: all repairs with product or test, exit codes and log names, tasks not run with reasons, and remaining failures. An unrun or failing check is reported as such.

## 9. Left open

- **Untagged test files.** Closed by section 10.4.
- **Stale replay programs.** `odin/workplan/replay`, `odin/workboard/treereplay` and `tests/workdeliverables/model` do not compile because a switch misses cases, and `tests/memory/harness` and `tests/memory_retention/harness` name `store.hook`, which does not exist in a default build. Some may need a define that a plain `odin check` does not pass. It was the same before this attempt. Not examined.
- **Refused promotion.** After P3, the card on the second board and the intent stay, so the same title is refused there again. A real repair needs a hand-back key that includes the board, which changes a stored format.
- **Unknown failures.** The inventory is not complete. Other harnesses may still keep private stores below the volume root.

## 10. Repairs of the second attempt

The merge with `noko-custom-models` ended the reservation in R6. Product behaviour in those packages is unchanged: only test sources got a build tag.

### 10.1 `verify:local-cursor` (test wrong)

The task pinned Miko 7d9eb47 as a literal, while the reviewed gitlink is 8eaa64a. It now compares the checked out revision with the gitlink recorded in the index, so a reviewed pin update needs no second edit and an unreviewed checkout still fails. Control, run on a throwaway repository with the exact line from `mise.toml`: recorded revision exit 0, another revision checked out exit 1, recorded pin moved to that revision exit 0.

### 10.2 `verify:provider-transport` (test wrong, three causes)

1. `deps/host-cmd` inspected `odin/cmd`, which holds only the entry packages `noko` and `noko-storage`. Both are now inspected. The rule that the transport must not depend on anything below `odin/cmd` is unchanged.
2. `deps/replay-consumer` inspected the consumer without `-define:PROVIDER_TRANSPORT_TRACE=true`. The `Trace` names exist only under that define, by design (`trace_adapter.odin`). The step now passes it.
3. Under the private `HOME`, a mise shim for `clang` refused the untrusted `mise.toml`. The gate sets `MISE_TRUSTED_CONFIG_PATHS` to the checkout for the fixture children only. This covers the launch acceptance, the loopback build (which passes `MISE_*` through) and the CLI checks. No other harness was found that starts a compiler under a private `HOME`.

### 10.3 `verify:durable-window`

The `vendor/raven` finding in the `runstate` boundary was P1 again (the replay test of `httpgrant` reached `runstate` through `flowrun`). Both package boundaries of the step pass. `odin/runstate/window_test.odin` was also untagged.

### 10.4 Untagged test sources (product defect)

564 sources under `odin/` named `*_test.odin` (with or without a target suffix) or importing `core:testing` had no `#+test`, so every build that imported their package compiled them. Each got `#+test` as its first line and nothing else changed. Comparing `odin check` of every package below `odin/` and `tests/`, with defines off and with them on, showed no new compile failure. All 243 literal `deps.py` commands of `mise.toml` pass.

`scripts/check-test-tags.py` now enforces the rule and runs in `verify:packages`. It first runs its own control on a planted tree (untagged by name, by import, by a tag below the package clause, and two sources that must pass). Untagging `odin/runstate/window_test.odin` in a copy of the tree makes it fail and name that file.

Gekko gaps: none. This slice has no window or Metal code.
