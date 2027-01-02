# Noko faults in tool checks

Design for slice `noko-faults-tools`, base commit `6a7d2fe`. It covers nine tasks of the full
suite that fail. Six are repaired here. Three stay open: they need changes in packages that this
slice may not edit.

Everything below was found by reading the sources, the reviewed contracts and the logs of the full
suite run on `3f1178b`. Nothing was built, run or proved for this design.

## 1. Verdicts

| # | Task | Wrong side | Result |
| --- | --- | --- | --- |
| 1 | `verify:plugin-owner-policy` | check | repaired |
| 2 | `verify:local-plugin-lifecycle` | check | repaired |
| 3 | `verify:cache-maintenance` | check | repaired |
| 4 | `verify:workflow-copy` | place of the fixtures. The product's message also misleads | both repaired |
| 5 | `verify:storage-soko` | check | repaired |
| 6 | `verify:mail-collection` | replay runner | repaired |
| 7 | `verify:review-persist` | **product**, layering in `odin/flowrun` | open, section 9 |
| 8 | `verify:review-skip` | same fault as 7 | open, section 9 |
| 9 | `verify:windows` | **product**, cost in `odin/runstore` and `odin/runhost` | open, section 9 |

### 1. Three `plugin` guards

`tests/plugin_owner_policy/check.py:698` expects two dispatch lines that test
`args[1] == "plugin"`. `odin/cmd/noko/main.odin` has three: `:309` for `download|action|exec`,
`:314` for `config-dir|config`, `:319` for the registry words. The first came with the reviewed
acquire slice, and `noko-cli-package-and-loop-integration.md:26` states that the three word sets
are disjoint. The product is right.

Two later expectations in the same file are stale and were hidden by this failure:

- `:277` expects `plugin config-dir is unsupported`. `config_dir_suite` (`:379`) in the same file
  already requires the command to work.
- `:281-283` expects the usage text from before `install` and the other owner words.

### 2. The old command family

`family()` in `tests/pluginregistry/check.py:494` has six failures out of 1139 checks:

| Case | Old expectation | Contract |
| --- | --- | --- |
| `config-dir fixture` | exit 1, unsupported | `noko-durable-local-plugin-config.md:16`: one absolute path and LF |
| `config show` | no blank line at the end | the document ends with LF and is printed as a line. Rust `config.rs:107` at `3c7ee38` uses `println!`. `World.show` in the owner policy check already expects it |
| usage of `enable`, `disable`, `log`, `list --output yaml` | short text | `odin/pluginregistry/request.odin:121` |

`tests/plugin_local_lifecycle/check.py` runs after this script and was therefore never reached.

### 3. 540 bytes are enough

`tests/cache_maintenance/cli_check.py:196` says that 540 bytes cover the charge but not the
envelope. The contract (`noko-local-cache-maintenance.md`, "Get distinguishes ...") bounds two
separate values: the charge per hit and the complete encoded result.

- Charge of `k0000`: payload `null` 4 + key 5 + scope `s` 1 + 512 = 522.
- Envelope of the same entry: about 467 bytes, counted by hand from the field list.

Both are below 540, so exit 0 is correct. The test never reached the envelope bound. The code
applies both bounds (`apply_get`, `odin/cache/ops_darwin.odin:570` and `:588`).

### 4. Fixtures below a shared volume root

The publisher refuses an ancestor that belongs to root and is writable by its group
(`safe_ancestor`, `odin/workflowcopy/local/publish_darwin.odin`). `noko-workflow-new-and-checkout.md:12`
requires this. The build volume's root is `root:wheel 0775`, and both scripts create their fixtures
below it. `tests/private_scratch.py` was written for this situation, but these two scripts do not
use it.

The product's message is a real, small fault. It says "the parent must be an owned mode 0700
directory without links", although the parent is exactly that and a directory above it was refused.
The user is sent to the wrong place.

### 5. A flag in the middle of a pattern

`tests/storage_soko/proofs/check.py:115` has `(?m)` inside the expression. Python 3.13 rejects it.
Read by hand, the rest of the script agrees with the sources: 20 variables, 13 decisions, 17
witnesses, one match for each source mutant, and 23, 23 and 30 declared tests.

### 6. A trace with only its first state

`shrink.py` searches for the shortest failing prefix. `denial_run` diverges at step 1 under
`bypass_grant`, so the search also tries the prefix that holds only the first state. That prefix
replays cleanly, but `odin/connectors/gmail/replay/main.odin:281` exits 1 when `steps == 0` and
prints nothing. The shrinker reports "Runner crashed or failed without a step diagnostic".
**Nothing crashes.** The runner reports a clean replay as a failure.

## 2. User journey

1. A user runs `noko workflow checkout one` below a volume root that others can write. The refusal
   now names both possible causes: the parent, or a directory above it.
2. A maintainer runs one of the six tasks and gets a verdict about the product, wherever the
   checkout lives.
3. A maintainer runs `verify:known-faults-tools` and sees the repaired cases without the long
   gates.

No other output, exit status, stored byte or permission changes.

## 3. Invariants

- F1. Exactly three dispatch guards test `plugin`, adjacent and in the order acquire, policy,
  registry. Each calls its own owner.
- F2. `config-dir ID` prints `<home>/.noko/plugins/config/ID` and LF. On a complete store it
  changes nothing.
- F3. `cache get` succeeds exactly when the limit covers the summed charge **and** the encoded
  result.
- F4. A checkout destination is refused when others can write any directory above it. A directory
  of the caller that only its group can write is allowed.
- F5. A proof with `sorry`, `axiom`, `native_decide`, `unsafe` or a line `admit` is refused.
- F6. The gmail runner exits 0 for every trace that replays cleanly, also with zero steps. The
  gate, not the runner, requires steps, and requires their exact number.
- F7. No limit or timeout is raised. The 540 byte case is replaced by four exact boundary cases.

## 4. Packages, API, ownership, failure paths

No package, import or public Odin name is added, except one test program. No state machine or
arithmetic changes, so no new Quint model or Lean proof is needed. The existing
`odin/connectors/gmail/model.qnt` supplies the trace for case 6.

Production changes:

- `odin/cmd/noko/workflow_copy_darwin.odin`: one message text. The status `Unsafe_Destination`
  and exit 1 stay.
- `odin/connectors/gmail/replay/main.odin`: the end of `main`. Exit codes from `q.run_cli` pass
  through unchanged. No runs is still exit 1, now with a message.

Neither adds an allocation, thread, handle or pointer. The program in `cache_cli` only passes
borrowed arguments on.

## 5. Files

| File | Change |
| --- | --- |
| `odin/cmd/noko/workflow_copy_darwin.odin` | message |
| `odin/connectors/gmail/replay/main.odin` | end of `main` |
| `tests/gmail/check.py` | exact run and step counts |
| `tests/plugin_owner_policy/dispatch.py` | new, F1 |
| `tests/plugin_owner_policy/check.py` | uses it, `family_suite` |
| `tests/pluginregistry/check.py` | `family`, `--only` |
| `tests/cache_maintenance/cli_check.py` | `output_budget`, optional group names |
| `tests/workflow_copy/check.py`, `consumer_check.py` | private fixtures, group `ancestor`, `--only` |
| `tests/storage_soko/proofs/holes.py` | new, F5 |
| `tests/storage_soko/proofs/check.py` | uses it |
| `tests/known_faults_tools/check.py`, `mutations.py`, `cache_cli/main.odin` | new |
| `mise.toml` | new task, one entry in `[tasks.test]` |

Do not edit `flowplan`, `flowrun`, `runhost`, `runstore`, `planhost`, `vendor/` or
`odin/planhost/tests/review_persist_deps.py`.

## 6. Acceptance cases

| Case | Expected | Where the value comes from |
| --- | --- | --- |
| A1 real `main.odin` | no fault | F1 |
| A2 first guard removed; first two swapped; another `if` between them; third guard calls the policy owner | a fault each | F1 |
| A3 `family` of the registry check | section 1.2 | contracts named there |
| A4 `family_suite` of the owner policy check | same path and usage text | same |
| A5 `get k0000`, limit 521 / 522 | exit 1 / 0 | 4 + 5 + 1 + 512 |
| A6 `get` with a key of 300 `k`, limit N-1 / N | exit 1 / 0 | N is the length of an unlimited answer without LF. The charge is 4 + 300 + 1 + 512 = 817. The key appears twice in the answer, so N is well above 817, and the test asserts `N - 1 > 817` |
| A7 checkout below a 0777 ancestor with a 0700 parent | exit 1, full new message, nothing created | F4 |
| A8 the same after `chmod 0755` | published | F4 |
| A9 publisher consumer with ancestors 0777, 0757, 0775, 0755 | refused, refused, published, published | F4 |
| A10 the storage proof; the proof plus one planted hole of each of five kinds | clean; a hole each | F5 |
| A11 `denial_run`, clean runner | exit 0, `gmail replay runs=1 steps=3` | the witness has three actions after `init` |
| A12 its first state only | exit 0, `gmail replay runs=1 steps=0` | F6 |
| A13 no argument | exit 2 | usage status of `run_cli` |
| A14 `shrink.py` with the `bypass_grant` runner | exit 0, two states left | the first action has `auth = 1` and must be denied |

Mutation controls (`mutations.py`). Each edits one line in a staged copy. The unedited copy must
pass first.

| Control | Edit | Must fail |
| --- | --- | --- |
| M1 | the runner refuses `steps == 0` again | A12 |
| M2 | `safe_ancestor` accepts every directory of the caller | A9, mode 777 |
| M3 | `apply_get` ignores the charge | A5, limit 521 |
| M4 | `apply_get` ignores the encoded size | A6, limit N-1 |

M3 and M4 run `cache_cli`, a program that contains only the cache command, so that no second
`noko` is built. A2 and the planted holes of A10 are the controls for the two text checks.

## 7. The mise task

Add `"verify:known-faults-tools"` as the last entry of `depends` in `[tasks.test]`, and add after
`[tasks."verify:command-steps"]`:

```toml
[tasks."verify:known-faults-tools"]
description = "Repaired cases of the plugin, cache, workflow copy, storage and gmail gates, each with a control, without repeating those gates"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
root=$(python3 -B scripts/odin_paths.py)
mkdir -p "$root"
scratch=$(mktemp -d "$root/run.XXXXXXXX")
trap 'chmod -R u+rwx "$scratch"; rm -rf "$scratch"' EXIT
export TMPDIR="$scratch" TMP="$scratch" TEMP="$scratch"
python -B tests/known_faults_tools/check.py "$check_noko" "$scratch"
python -B tests/known_faults_tools/mutations.py "$scratch/mutations"
'''
```

## 8. Implementation instructions

1. **Message.** In `copy_report`, case `.Unsafe_Destination`, use:
   `invalid destination: the parent must be an owned mode 0700 directory without links, and every directory above it must belong to you or root and not be writable by others`.
   Existing tests match the prefix `invalid destination` and stay valid.

2. **Gmail runner.** Replace the last line of `main` with:

   ```odin
   // A trace can hold only its first state: the shrinker probes that prefix.
   // The gate requires steps, from the counts printed here.
   if runs == 0 {
   	fmt.eprintln("gmail replay: no trace was replayed")
   	os.exit(1)
   }
   fmt.printfln("gmail replay runs=%d steps=%d", runs, steps)
   ```

3. **Gmail gate.** In `tests/gmail/check.py`, before `replay-clean`, compute
   `steps = sum(len(json.loads(t.read_text())["states"]) - 1 for t in traces)`. Require `steps > 0`
   and the line `gmail replay runs={len(traces)} steps={steps}` in the output of both
   `replay-clean` and `replay-clean-final`.

4. **Dispatch.** Create `tests/plugin_owner_policy/dispatch.py` with
   `dispatch_fault(source) -> str | None`, standard library only.
   - Collect the stripped lines that start with `if `, with their line numbers, as the check does
     now. Those containing `args[1] == "plugin"` must equal, in order:
     `if len(args) >= 3 && args[1] == "plugin" && plugin_exec_word(args[2]) {`,
     `if len(args) >= 3 && args[1] == "plugin" && (args[2] == "config-dir" || args[2] == "config") {`,
     `if len(args) >= 3 && args[1] == "plugin" &&`.
   - They must be neighbours in the list of all `if ` lines.
   - The first `os.exit(` line after each guard must be `os.exit(plugin_exec_main(args[2:]))`,
     `os.exit(plugincli.process_main(args[2:]))` and `os.exit(pluginlocal.process_main(args[2:]))`.

   In `check.py`, replace the block at `:694-700` with
   `fault = dispatch_fault(...)` and `require(fault is None, fault)`.
   Add the script's own directory to `sys.path` before importing `dispatch`, because the focused
   check loads this module by path.

5. **Owner policy family.** Move the block "The lifecycle words keep their own owner" from
   `cli_suite` to a module function `family_suite(work, binary, label)`, and call it from the same
   place. Keep the order: policy words, `list`, `enable`, `disable`, `log`. This keeps those cases
   on an absent store. Expect the full usage text of `request.odin:121` as a literal, with the
   prefix `noko plugin: error: `. Move `config-dir fixture` to the end, because it creates the
   store: expect `f"{store_of(family.home)}/config/fixture\n"`, repeat it with an unchanged
   `snapshot`, then expect `list` to print nothing.

6. **Registry family.** In `tests/pluginregistry/check.py`:
   - set `LIFECYCLE_USAGE` to the prefix, the same full literal and LF
   - replace the `config-dir` rejection: take a snapshot,
     `exact(["config-dir", "fixture"], out=f"{w.store()}/config/fixture\n")`, and check that the
     snapshot is unchanged
   - expect `config show` to end with `["writer"]\n\n`
   - accept `--only NAME` before the scratch argument. An unknown name exits 2. Without the option
     every group runs, as today.

7. **Cache budget.** In `cli_check.py` remove the comment and the 540 line from `boundaries()`; keep
   the limits 1 and 67108864. Add `output_budget()` with its own `private("budget")` root:
   - store `k0000` with payload `null`, then A5 with `charge = 4 + 5 + 1 + 512`
   - in a second cache of that root store `"k" * 300` with payload `null`. Take
     `n = len(run("get", ...).encode()) - 1`, then A6.

   `main` creates `HOME` and `FILES` first. With names in `sys.argv[4:]` it runs only those groups
   from a dictionary of the argument-free groups. An unknown name fails. Without names it runs
   everything, `output_budget` included. Keep the last line `cache CLI checks ok`.

8. **Workflow copy fixtures.** In both scripts add `tests` to `sys.path`, import `private_scratch`,
   and create the base with `private_scratch(os.environ['TMPDIR'])`. In `check.py` make one
   directory per binary below it. The helper removes it at exit, so drop the `rmtree` calls. Logs
   and binaries stay in the Raven run directory.
   - `consumer_check.py`: add group `ancestor`. Below `case.parent` create `shared` and
     `shared/inner` (0700). For each mode of A9 `chmod` `shared`, run with destination
     `inner/out-<mode>`, and require the status and whether the leaf exists. Put the mode in the
     assertion message, as `ancestor 777`.
   - `check.py`: add group `ancestor(f)`: `init`, import `one`, then A7 with the complete message
     and LF, then A8.
   - Both accept `--only NAME`, repeatable, before the positional arguments.

9. **Holes.** Create `tests/storage_soko/proofs/holes.py` with `find_hole(text) -> str | None`,
   using `re.search(r"\bsorry\b|\baxiom\b|\bnative_decide\b|\bunsafe\b|^\s*admit\s*$", text, re.M)`.
   Use it at `check.py:115`. The directory is already on the path because the script runs from it.

10. **Test program.** `tests/known_faults_tools/cache_cli/main.odin`: package `main`, imports
    `core:os` and `../../../odin/cachecli`. Exit 2 unless `os.args[1]` is `cache`, otherwise
    `os.exit(cachecli.process_main(os.args[2:]))`.

11. **Focused check.** `tests/known_faults_tools/check.py NOKO SCRATCH` runs A1 to A14 in the
    foreground, prints one line per case, runs all cases and exits 1 if any failed.
    - Load the text helpers and the owner policy module by path with `importlib`. Its `main` is
      guarded.
    - Run the other scripts as children: `pluginregistry/check.py --only family`,
      `cli_check.py NOKO HARNESS SCRATCH output_budget`, `workflow_copy/check.py --only ancestor`,
      `consumer_check.py --only publication --only ancestor`. The budget group does not use the
      harness, so pass NOKO there. Give each child its own new 0700 directory.
    - Build the consumer, the clean runner and the runner with `-define:GMAIL_MUTANT=bypass_grant`
      once each, with `*check_modes.plain()`.
    - Get the trace with `quint test odin/connectors/gmail/model.qnt --backend rust --match
      '^denial_run$' --out-itf ...`. Require four states. Write the one-state copy with `json`.
    - Pass `RAVEN_RUN_DIR` to the runners and `RAVEN_RUNNER_BIN` to `shrink.py`, as the gmail gate
      does.

12. **Controls.** `mutations.py WORK` follows `tests/command_steps/mutations.py`: stage `odin`,
    `tests/workflow_copy`, `tests/cache_maintenance`, `tests/known_faults_tools`,
    `tests/private_scratch.py` and `scripts`, link `vendor`, require the old text exactly once, run
    the unedited copy, then the edited one. A failed build does not count as caught.
    - M1: `if runs == 0 {` becomes `if runs == 0 || steps == 0 {`. Use a trace from the staged
      model. The reason to match is the runner's `no trace was replayed`.
    - M2: `if m.uid == u64(posix.geteuid()) {return m.mode & 0o002 == 0}` becomes
      `if m.uid == u64(posix.geteuid()) {return true}`. Reason `ancestor 777`.
    - M3: `if size > max_bytes - used {` becomes `if false && size > max_bytes - used {`. Reason
      `'521'`.
    - M4: `return bounded(out^, max_bytes)` becomes `return .None`. Reason `exit 0 want 1`.

    `private_scratch` looks for `scripts/odin_paths.py` next to `tests`, which is why `scripts` is
    staged.

13. **mise.toml.** Section 7, nothing else.

14. **Read again.** Trace each case by hand. Run the allowed type check, which includes the safety
    check. In `notes/implementation.md` list every test, model and control as NOT RUN.

## 9. Open

**Layering, tasks 7 and 8.** `odin/planhost/tests/review_persist_deps.py:138` refuses
`vendor/miko/httpturn` and `vendor/odin-http-client/odin/http` below `odin/runstate`. The path is
`runstate` → `flowrun` (`turns_darwin.odin:24-25`) → `httpgrant` → `httpturns` → the client.
`noko-workflow-http-grants.md:25` places HTTP in `flowrun` and `runhost`, so `runhost` may reach it.
`runstate` and `runstore` hold state and records and may not. **The check is right and its list is
not extended.**

`flowrun` mixes the pure plan and scheduler with the process and HTTP hosts. The repair is a
separate pure package:

- Move plan, types, machine, scheduler, window, review and question decisions out of `flowrun`.
- Let `runstate` and `runstore` import only that package.
- Keep `access`, `decide`, `dispatch_darwin`, `host_darwin`, `run`, `standalone`,
  `standalone_darwin`, `turns`, `turns_darwin` and `usage` in `flowrun`.
- Then give the check one allowed set per package, with the two HTTP directories for `runhost` only.

This also removes the agent and process packages from `runstate`. It belongs to the owner of
`flowrun`. Until then both tasks fail, and the steps of `verify:review-persist` after this check
give no evidence.

**Window cost, task 9.** The case with 254 items reached the 300 s limit in
`tests/durable_window/cli_common.py:42`. Each item commits Reserve, Dispatch and Complete, about 768
commits in total. By reading, one commit scans the complete image about seven times:

| Place | Scans |
| --- | --- |
| `append_internal`: `validate_selected_once`, `stage_append`, `prepare_pending` | 3 |
| receipt: `classify_receipt` and `revalidate_receipt`, each through `inspect`, which scans twice | 4 |

Each dispatch adds two more through `window_journal_owner_ok`. That is about 768² / 2 × 7, or two
million frames of 1088 bytes read and hashed. **This grows with the square of the item count.** The
same path also makes about eight `F_FULLFSYNC` calls per commit. That part is linear, but may be as
expensive on an external disk. The split was not measured, and the same script passed in two other
runs, so machine load matters too.

The limit stays. Proposal for the owner of `runstore` and `runhost`:

1. Measure hashing against `F_FULLFSYNC` first.
2. Let the live owner keep the inode, size and digest of the prefix it verified itself. An append
   then checks those and hashes only the new frame. Opening, recovery and takeover keep the full
   scan.
3. State as an invariant which outside changes would no longer be noticed between two commits, and
   have it reviewed. This weakens a check, so it is not a plain optimization.

`window_cache_copy` in `odin/runstate` also grows with the square, but copies few bytes. It is not
the cause and stays.

**Other runners.** About 30 other replay programs also exit 1 when `steps == 0`, for example in
`odin/memory`, `odin/searchindex`, `odin/topics` and `odin/cachepolicy`. This matters only where a
gate shrinks a trace that fails at its first step. No other listed failure has this cause.

**Not covered by a fixture.** A group-writable ancestor owned by root cannot be created without
root. A7 and A9 use directories of the caller instead.

**Most likely to need attention in the build phase:** stages that no recent run has reached. These
are everything after the guard check in the owner policy gate, all of
`tests/plugin_local_lifecycle/check.py`, the storage gate from the Lean step on, the gmail gate after
the first shrink, the cache groups after `boundaries`, and the workflow copy cases after the first
publication.
