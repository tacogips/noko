# noko-p3-events: repair the event, run and step checks of the first full build

Base commit `3fc3e23`. Phases 1 and 2 were written without building. This slice repairs what the
first full run found in 25 tasks and in `verify:container-steps`.

Words used below: **seen** means a command was run for this design. **Trial** means the repair was
made in a scratch copy and the named command was run there. Nothing in the checkout was changed
except this file. Section 13 lists what was not run.

## 1. Verdicts

| # | Task and failure | Wrong side | Caused by | Evidence |
| --- | --- | --- | --- | --- |
| 1a | container-steps: `the timed out leader stayed` | check | `9e00934` | read; trial 11 of 11, also with a deadline of 1 ns |
| 1b | container-steps: the fake engine needs a Python path without spaces | check | `e0fb96f` | trial: all stages and 11 controls pass |
| 2 | schedules: the first run never ends | **product** | `a89b738` (recompile without inputs), used by lists since `0f4a03d` | seen; trial: `completed` |
| 3 | events-emit-serve: `payloads_past_the_reader_limit` | owned by noko-p3-commands | `db4ef44` | still fails at the base |
| 4 | loop-ops: `rerun_unsupported_carry` | check | rule `73afec2` | trial |
| 5a | graphql-session-manager-cli: `invalid_plan`, then `confirmed receipt unavailable` | check | rule `15d7d38` | trial |
| 5b | the same: `text send` | check | `a89b738` | trial |
| 5c | the same: `inbox order` | check | `a89b738` | trial |
| 6a | research-mesh: 12 times `research host binding unavailable` | check (place of the fixtures) | `0cd28e3` | trial |
| 6b | research-mesh R3, hidden behind 6a | check | `0cd28e3` | trial |
| 7a | specialist-serve: `c through specialist_continuations_task: false` | check | `a378c16` | query plan printed |
| 7b | specialist-serve: 4 errors in `verify:verdicts` | check | `541cb37` | trial |
| 8a | device-approve: a refused allocation is reported as success | **product** | `49c1912` | trial |
| 8b | device-approve: the next line then panics | **product** (`work_open`) | `a89b738` | trial: 12 of 12 |
| 8c | device-approve: `a poll failed beside the command` | check | `21cf112` | seen: 194 times 200, 6 times 503 |
| 9a | workflow-copy: cleanup failures | check (place of the fixture) | `b4f53a6` | trial |
| 9b | workflow-convert: copy without datastep accepted | check | `7b2e026` and the later data imports | trial: whole check passes |
| 9c | the lines `FAIL unit-none`, `FAIL evidence-*`, `FAIL call ... timeout` | no fault | - | printed by the checks' own controls, which pass |
| 10a | dynamic-fanout, workflow-calls: `forbidden odin/flowplan` | rule | `ef81a12`, `7b2e026` | see 2.10 |
| 10b | dynamic-fanout, workflow-calls: faults hidden behind 10a | check | `5bb4574`, `7b2e026` | trial |
| 10c | workflow-calls: mutation control M6 survives | **open** | `7b2e026` | seen in the trial, see 2.10 |
| 11 | model-discovery, custom-models: `CLAUDE_MODEL_SHA2` | product (a name) | `38d715a`, `3f52348` | trial |
| 12a | command-steps: `str` + `bool` | check | `78e27d7` | trial |
| 12b | command-steps: a control waits 12 minutes, hidden behind 12a | check | `26272ce` | trial: `mutation controls: 0 failures` |
| 12c | delegate-agents: no test binary | check (task) | `e4139bf` | read; `verify:instance-agents` already does it right |
| 12d | app-workflows: a manifest without integrity | check | test `7a9576b`, rule `a89b738` | trial: 33 of 33 |
| 12e | app-runs: `0 summaries` | product (test switch only) | `438a105` | trial |
| 12f | known-faults-runtime | check | `e0fb96f` | read |
| 12g | data-steps: gather | check | `9b6f091` | trial |
| 12h | legacy-profile, full-access | none left | repaired by harness and units | seen: pass |
| 12i | git-steps, step-combinations | owned by noko-p3-proofs | reserved name `next`; `StepGrant.lean:81` | seen: still fail |
| 13 | cli-package: `<volume with a space>` | check (place of the fixtures) | mise task | trial: 14 cases, 7 controls |

Three product defects change behaviour: 2, 8a and 8b. Items 11 and 12e change production files
without changing what the product does.

## 2. Verified gap

### 2.1 container-steps

`probe` in `odin/containercli/engine_darwin.odin` kills the group and reaps the leader on every
failure. The test (`engine_darwin_test.odin:254-257`) allows 500 ms and then asserts
`number_of(slow) > 1 && kill(...) != .OK` as one condition. On a loaded machine the deadline can
pass before the shell has written its number. `number_of` is then 0 and the message blames a leader
that nobody looked for. This explanation is inferred: the test passed in every run made here.

After that the task stops at `tests/container_steps/check.py:809`. `PYTHON` (line 44) is
`os.path.realpath(sys.executable)`. The real interpreter lies below `<volume with a space> SSD`, and a
`#!` line cannot hold a space. `sys.executable` itself has no space. `tests/step_combinations/check.py:191`
uses the same value as `cont.PYTHON`.

### 2.2 schedules

The run ends: its journal, receipt and log say so. `noko session show 1` says `unreadable`.

1. `session_row` (`odin/cmd/noko/default_session_darwin.odin:153`) calls `runhost.status_snapshot`
   (`odin/runhost/main_darwin.odin`), as `odin/appscreens/runs/store_darwin.odin:65` does.
2. `execute_reopen` (`odin/runhost/execute.odin`) verifies the binding, the journal and the digest
   of the frozen source. For a catalog run it then compiles that source again with the inputs of
   the *request*: `admit_source_inputs(source_buf[:sn], input_view(&s.req.inputs), true, s.a)`.
3. A list has no inputs to give. A workflow with a required parameter gives `invalid_input` (seen).
   An overridden default would compile to another instance, which `catalog_reopen_matches` refuses
   (read, not run).

So every finished run of a workflow with parameters is unreadable in `session list`, `show`,
`latest`, in the TUI pages that use `session_row`, and on the app's Runs page.

### 2.3 events-emit-serve

`payloads_past_the_reader_limit` gets "not parsed" where it wants `Too_Large`. The brief gives this
cause to noko-p3-commands when that slice owns it, and it does. Nothing is changed here.

### 2.4 loop-ops

`tests/loop_ops/cli_cases.py:152` recovers from `mid`. Its input is the output of the literal step
`start`. `carry_of` (`odin/runhost/rerun_selection.odin`) carries only agent results, on purpose:
`tests/rerun_evidence/processes.py:598` and `tests/graphql_rerun/check.py:542` assert the refusal.
Seen with the built command: `--from-step start` and a gate on `start` succeed with form `empty`;
`mid` and a gate on `mid` exit 1 with `noko: workflow rerun: rerun_unsupported_carry` and leave no child.

### 2.5 graphql-session-manager-cli

* `World(waves=True)` puts a question on both fan-outs. `bind_question` (`odin/flowcore/question.odin`)
  allows one question for each plan. Without the second question, `advance` would run to the end,
  but `interrupted_flow` needs a head that moved and is not terminal. Trial: the first worker of the
  second wave stalls, the owner is killed, and the head is at revision 20 (it was 9) without a
  terminal. All checks of `interrupted_flow` then pass unchanged.
* `text send` sends no manager ID and expects `"m"`. `docs/migration/noko-graphql-manager-operations.md`
  specifies "the supplied managerSessionId or the historical empty string". The product returns `""`.
* `inbox order` sorts by `ord`. That number counts per manager (`UNIQUE(manager, ord)` in
  `odin/managerjournal/journal_darwin.odin`), so `comm-7-1` and `comm-8-1` tie. The expected list is
  the order of insertion, which is `rowid`.

### 2.6 research-mesh

`odin/researchcli/binding_darwin.odin` refuses a directory with an ancestor that others can write.
`<volume with a space> SSD` is `drwxrwxr-x root:wheel`, and the fixtures lie below it. The rule is right.
With private fixtures only R3 fails: its drone exits with 7 and sends no result. `result_of`
(`odin/delegate/delegate.odin`) calls that `Unknown`, and `docs/migration/noko-delegate-agents.md`
reserves `FailedError` for "the agent failed and no work is in doubt".

### 2.7 specialist-serve

The plan has the line `SEARCH c EXISTS USING INDEX specialist_continuations_task (task_id=?)`. This
SQLite turns the `EXISTS` subquery into a join and says so. The index is used. The test looks for the
prefix `SEARCH c USING ` (`odin/specialisthost/service_darwin_test.odin:709`).

`verify:verdicts` runs first and has its own fault. `541cb37` made `tests/graphql_models/check.py:333`
call `lp.drain()`. The stand-in at `tests/adapters_test.py:2251` has no `drain`. The `FAIL` lines
about refused connections and D16 above it belong to passing controls. `verify:research-mesh` and
`verify:delegate-agents` depend on `verify:verdicts` too.

### 2.8 device-approve

`mem.nil_allocator()` returns nil and **no error**, and so does `make`. `devices`
(`odin/webdevice/local/admin_darwin.odin:60`) looks only at the error and returns an empty list as a
success. With that repaired, the next assertion panics with `Allocation on uninitialized Arena
allocator`: `work_open` (`odin/authusers/local/store_darwin.odin`) has the same gap.

The journey expects 200 for every poll while `noko auth devices` runs. `21cf112` made the server
refuse a contended write at once, on purpose (`refuse_contention`), because one thread serves every
connection. Invariant 7 of `noko-device-approve.md` is narrower: no 503 *because of the clock*.

The task also fails on the Quint name `enabled`, which belongs to noko-p3-proofs.

### 2.9 workflow-copy and workflow-convert

`workflow_copy_cleanup_failures_are_diagnosed_once` builds its home below `TMPDIR`, which is on the
group-writable volume. `scripts/private_fixture.py` exists for this and passes here.

`tests/workflow_convert/check.py` stages four packages. `odin/flowplan` now also imports
`statestep`, which imports `cachepolicy`. The staged copy is therefore incomplete, and the control
that removes `datastep` sees five missing imports instead of one.

Both tasks also need `verify:documents-host`, which fails in `documents_path_allocation...`
(noko-p3-commands).

### 2.10 dynamic-fanout and workflow-calls

`odin/flowgraph` imports `flowplan` and `planhost` since `3b43668` (2026-12-18), so that one graph
reader serves both formats. `flowrun` needs `flowgraph`, and `runstate` needs `flowcore`, which reaches it
too. The rule lines require these packages and forbid `odin/flowplan`, which cannot hold together. It could not hold when it was
written on 2026-12-26. No other task forbids `flowplan` for these two packages. The purpose stays
valid: neither package may read the plan format itself, and neither imports it.

Behind the rule:

* `tests/dynamic_fanout/check.py:186,407`, `tests/data_steps/check.py:213` and
  `tests/workflow_calls/check.py` (`case_size`) feed the text `x` to a data step. The default
  `inputAs` is `json`, and "the incoming text must be one JSON value"
  (`docs/migration/noko-data-steps.md:252`). The product answers `input`, as designed.
* `wave(name, items, ...)` in `tests/workflow_calls/check.py:138` cannot take the keyword `items`
  that lines 228 and 637 pass for `fanoutDecl`.
* `dynamic_wave.qnt` (reserved name `item`), `calls.qnt` (parse error at 20:53) and
  `DynamicWave.lean:35` (`omega`) belong to noko-p3-proofs.
* Control M6 of `tests/workflow_calls/mutations.py` removes
  `if terminal {drain_slots(s)}` from `fill_calls` (`odin/runhost/call_view_darwin.odin:133`) and
  `case cancel` still passes. Either the case does not hold the child open until the report is made,
  or another join already covers it. This was seen once and is not settled.

### 2.11 The model name check

`tests/model_discovery/names_check.py` reads `CLAUDE_MODEL_SHA2` in the comment at
`odin/runhost/profile.odin:154` as a model name.

Can old records be read without the constant? No, not without changing them. A version 1 manifest
stores the model text, but nothing in it says "this one is retired". Treating every version 1 Claude
slot as history would do without the constant, and would also stop runs that can be started today:
`test_historical_claude_digest_is_pinned` asserts that another version 1 model stays launchable. The
configuration does not know old models. So the constant is renamed and the check is not touched.

### 2.12 The rest

* **command-steps.** In `unit_reports` (`tests/command_steps/controls_check.py:157`) the stand-in has
  a parameter `text`, and the caller passes `text=True` as `subprocess.run` takes it. Behind it,
  `plugin_pid_evidence` (line 2202) starts `MARKING_DRIVER` without its fourth argument. The driver
  ends at once and each of six cases waits 120 s.
* **delegate-agents.** `odin test -out:` deletes the binary unless `-keep-executable` is given.
  `mutations.py` runs that binary again.
* **app-workflows.** `native_install_refuses_a_swapped_source` writes manifests without `integrity`.
* **app-runs.** `when MUTANT != "trust_output" {...}` (`odin/appscreens/timeline/reader.odin:264`)
  leaves `sha2` unused, and `-vet` refuses the mutant build.
* **known-faults-runtime.** Odin writes `The test was successful.` and `The test failed.` when one test
  runs. `passes` and `rejects` know only the plural words.

### 2.13 cli-package

`brew test` runs `#{bin}/noko --version` through a shell, as Homebrew does. Homebrew's own prefix has
no space, so the formula is right and the fake prefix is in the wrong place.

## 3. User journey

A user starts `noko events serve` with a schedule for a workflow that takes a parameter. When run 1
ends, `noko session show 1` says `completed` with the workflow name and version. `noko session list`
and the Runs page of the app say the same. A cancelled run says `cancelled`; a run that waits for an
answer is shown as waiting. No command asks for the parameters again. `noko workflow status --store`,
`resume` and `continue` still need the original inputs and refuse without them.

An administrator lists waiting devices. If memory runs out, the command fails instead of printing an
empty list.

## 4. Invariants

1. A summary is given only after the binding, the pin, the snapshot, the journal and the digest of
   the source were verified. A damaged run stays unreadable.
2. A summary is never authority. It starts, resumes, answers and writes nothing.
3. A summary and the committed journal agree on identity, revision and digest, or nothing is shown.
4. A run whose source compiles without inputs to the pinned instance keeps its full view, byte for byte.
5. A missing allocation is an error, also when the allocator reports none.
6. Fixtures move to a private place. No ancestor rule, limit, count or expectation is relaxed.
7. A probe leaves neither its leader nor a member of its group.

## 5. Package boundaries and API

No package is added and no import between packages changes. `odin/runhost` already imports `flowplan`,
`runstate` and `runstore`.

New public procedure in `odin/runhost/main_darwin.odin`:

```odin
// status_snapshot for lists. A catalog run whose parameter values are not
// supplied answers with what the journal alone proves: has_plan is false and
// steps, receipts and the question text are absent. Never authority.
status_summary :: proc(tail: []string, out: ^Report) -> int
```

`Request` (`odin/runhost/types.odin`) gets `summary: bool`, set only by `status_summary`.
`status_snapshot` keeps its signature and behaviour. The new file
`odin/runhost/status_summary_darwin.odin` holds private procedures only.

`tests/private_scratch.py` gets one keyword: `private_scratch(preferred, ..., plain=False)`. With
`plain=True` a base that contains white space is refused like an unsafe one.

`odin/flowrun` and `odin/runstate` may reach `flowplan` through `flowgraph` and may not import it.

## 6. Ownership and failure paths

* `status_summary` allocates nothing that outlives the call beyond what `status_snapshot` already
  does. `Report` is owned by the caller. `Summary_Observer` lives on the stack for one call of
  `st.committed`; it gets a `// lifetime:` comment.
* `st.committed` rereads without the writer lock while this owner holds it. A read error is reported
  as a store error. Another revision or digest is `Stale`.
* A held lock is still reported as busy, before any of this runs.
* `devices` returns before the transaction starts. `work_open` returns before the arena is used.
* The test's `kill_after_record` borrows a string from the test's frame for one call of `probe`.
* No thread is added.

## 7. Lean and Quint

Nothing new. No transition or arithmetic changes: the summary is a read of a verified journal, and
Park and Answer are already modelled in `odin/runstate`. Do not edit any `.lean` or `.qnt` file here;
noko-p3-proofs owns them.

## 8. Files

| File | Change |
| --- | --- |
| `odin/runhost/status_summary_darwin.odin` | new |
| `odin/runhost/types.odin`, `main_darwin.odin`, `execute.odin` | field, procedure, two branches |
| `odin/runhost/profile.odin`, `profile_test.odin` | rename |
| `odin/cmd/noko/default_session_darwin.odin`, `odin/appscreens/runs/store_darwin.odin` | call `status_summary` |
| `odin/webdevice/local/admin_darwin.odin`, `odin/authusers/local/store_darwin.odin` | length checks |
| `odin/appscreens/timeline/reader.odin` | the test switch |
| `odin/appscreens/flows/flows_test.odin`, `odin/containercli/engine_darwin_test.odin`, `odin/specialisthost/service_darwin_test.odin` | tests |
| `odin/flowrun/tests/claude_fixture.py` | one more action |
| `tests/run_defaults/cli_check.py` | regression for the summary |
| `tests/{container_steps,step_combinations,loop_ops,graphql_session_manager,research_mesh,device_approve,workflow_convert,dynamic_fanout,workflow_calls,data_steps,command_steps,known_faults_runtime,cli_package}` | see section 11 |
| `tests/adapters_test.py`, `tests/private_scratch.py`, `tests/launch_profiles/sources.py` | see section 11 |
| `docs/migration/noko-model-discovery.md:715`, `noko-device-approve.md:311` | the new name; the new wording |
| `mise.toml` | five tasks, section 11 |

## 9. Acceptance

Expected values come from the documents and from independent encoders, not from the product.

| Check | Expectation and where it comes from |
| --- | --- |
| `verify:schedules` S3, S4 | run 1 `completed`, `cancelled`; unchanged assertions |
| `verify:run-defaults` case M, extended | after `run param --var p=x`: `show 1` has status `completed`, workflowId `param`, version `1`; `list` shows runs 1 and 2 as completed; flipping one byte of the frozen `source` gives `unreadable`; no file of the run changes |
| `workflow status --store ROOT --run-id N` on that run without inputs | still refused, exit 1 |
| container-steps leader test | the number is written, and that process is gone |
| device-approve suite | `Store_Unavailable`, `Unavailable`, 12 of 12 |
| loop-ops | children 6 and 7 with parent 5 and form `empty`; `mid` and a gate on `mid` refused, no child 8 |
| session manager | receipt with `""`; insertion order; both managers' `(manager, ord)` rows |
| research R3 | `FailedError` for a reported failure, `Unknown: outcome_unknown` for silence |
| app-workflows | digests from `package_digest` in `tests/local_package_contracts/cli.py`, which does not use the product |

Mutation controls. Each must fail for the named reason and pass again when undone:

| Control | Must fail |
| --- | --- |
| A. `summary_allowed` returns false | run-defaults case M: `unreadable` instead of `completed` |
| B. `fill_summary` is called before the source digest is compared | case M with the damaged source: readable |
| C. `observe_wait` ignores Park | a parked run with a parameter is not shown as waiting |
| D. `devices` loses its length check | device-approve suite, `failed_allocations_leave_no_transaction` |
| E. `os_reap` in `probe` is skipped after a timeout | `the timed out leader stayed` |

`tests/run_defaults` has no mutation driver. Run A to E in a private copy of the tree and record command,
exit status and log path of each. The
existing controls of every repaired task stay as they are.

## 10. The task `verify:container-steps`

It already exists and is already in `[tasks.test]`. It is kept exactly as it is:

```toml
[tasks."verify:container-steps"]
description = "Container steps: plan grammar, engine arguments, a fake engine with surviving containers, consent and sealed endpoint, removal after stops, crash recovery, Quint life cycle with production replay, old binaries, secrets and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
root=$(python3 -B scripts/odin_paths.py)
scratch=$(mktemp -d "$root/run.XXXXXXXX")
trap 'chmod -R u+rwx "$scratch"; rm -rf "$scratch"' EXIT
# HOME stays for the pinned tool caches. Every product child gets its own HOME.
export TMPDIR="$scratch" TMP="$scratch" TEMP="$scratch"
here="$(pwd -P)"
work="$RAVEN_RUN_DIR"
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/containerrun --require odin/commandrun --require odin/containerops --forbid odin/containercli --forbid odin/flowplan --forbid odin/flowrun --forbid odin/runstate --forbid odin/runstore --forbid odin/runhost --forbid odin/cmd --forbid vendor/raven
python -B "$deps" odin/containercli --require odin/containerregistry --forbid odin/containerrun --forbid odin/commandrun --forbid odin/runhost --forbid odin/cmd --forbid vendor
python -B "$deps" odin/flowplan --forbid odin/containerregistry --forbid odin/containerrun --forbid odin/flowrun --forbid odin/runhost --forbid vendor
python -B "$deps" odin/runhost --require odin/containerrun --require odin/containercli --forbid odin/cmd --forbid vendor/raven
opts="-vet -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"
for mode in $check_modes; do
  mkdir "$work/$mode"
  for suite in commandrun containerrun containercli flowplan flowplan/local noderun; do
    odin test "odin/$suite" $opts -o:"$mode" -out:"$work/$mode/$(echo "$suite" | tr / -)-tests"
  done
  for row in flowcore:1 runhost:6; do
    package="${row%:*}"; count="${row#*:}"
    fixture=$(mktemp -d "$work/$mode/$package.XXXXXXXX")
    mkdir "$fixture/.raven"
    names=$(python -B tests/container_steps/names.py "$package" "$count")
    out=$(cd "$fixture" && odin test "$here/odin/$package" $opts -o:"$mode" -define:ODIN_TEST_NAMES="$names" -out:"$work/$mode/$package-tests" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    printf '%s\n' "$out" | python -B tests/command_steps/names.py finished "$count"
  done
  odin build tests/container_steps/consumer -vet -vet-packages:main,containerrun -o:"$mode" -out:"$work/$mode/consumer"
  odin build odin/runhost/tests/driver -vet -vet-packages:main,runhost,containerrun -o:"$mode" -define:RUNHOST_DRIVER=true -out:"$work/$mode/driver"
done
model=odin/runhost/container_step.qnt
.raven/raven quint check "$model"
quint test "$model" --backend rust --match '_run$' --seed=12345
RAVEN_RUNNER=odin/runhost/container_replay .raven/raven quint test "$model" safe 1000 60 12345
python -B tests/container_steps/check.py pure "$work/none/consumer" "$scratch"
python -B tests/container_steps/check.py records "$work/none/driver" "$scratch"
python -B tests/container_steps/check.py process "$work/none/driver" "$scratch"
if [ -n "$check_release" ]; then
  python -B tests/container_steps/check.py pure "$work/speed/consumer" "$scratch"
fi
python -B tests/container_steps/check.py process "$check_noko" "$scratch"
python -B tests/container_steps/check.py noko "$check_noko" "$work/none/driver" "$scratch"
# The phase logs are a sibling of scratch and stay after the run.
python -B tests/container_steps/mutations.py "$scratch/mutations" "$root/container-logs.${scratch##*/}"
'''
```

## 11. Implementation instructions

Work in this order. Run at most two builds at a time. After each group run its task with
`mise run --skip-deps TASK`, once `noko:raven`, `build:noko-check` and `build:hako-sqlite` have run.

**Product**

1. `types.odin`, `Request`: add `summary: bool, // Status only: allow the reduced view of a catalog run`.
2. `main_darwin.odin`: add `status_summary`. It is `status_snapshot` with `req.summary = true` before
   `execute`. Put the shared part in one private procedure.
3. New `status_summary_darwin.odin`. The trial version, which worked:

   ```odin
   @(private)
   summary_allowed :: proc(s: ^Session) -> bool {
   	return s.req.summary && s.req.op == .Status && s.is_catalog && s.has_pin &&
   		s.req.inputs.n_pairs == 0 && s.req.inputs.n_dependencies == 0
   }

   // The frozen source has the right ID and definition and declares parameters,
   // so the missing values explain another instance. Anything else is damage.
   @(private)
   inputs_differ :: proc(s: ^Session) -> bool {
   	c, ok := catalog_snapshot_decode(s.cat_snap[:s.cat_snap_n])
   	if !ok || !admitted_id_is(&s.admitted, c.id) || s.admitted.revision != s.identity.definition || s.admitted.instance == s.pin {return false}
   	sum, summed := fpl.summary(&s.admitted.handle)
   	return summed && sum.parameters > 0
   }

   @(private)
   Summary_Observer :: struct {
   	pending:  bool,
   	key:      rs.Key,
   	revision: u64,
   }

   @(private)
   observe_wait :: proc(ctx: rawptr, revision: u64, digest: st.Digest, record: ^rs.Record) {
   	o := cast(^Summary_Observer)ctx
   	if record == nil {return}
   	#partial switch record.event.op {
   	case .Park: o^ = {true, record.event.key, revision}
   	case .Answer_True, .Answer_False: o^ = {}
   	}
   }
   ```

   ```odin
   @(private)
   fill_summary :: proc(s: ^Session, out: ^Report) {
   	wait: Summary_Observer
   	_, seen, status := st.committed(s.root_fd, s.identity.run_id, nil, nil, observe_wait, &wait)
   	if status.reason != .None {
   		set_store_error(out, status.reason, status.phase)
   		return
   	}
   	if seen.identity != s.identity || seen.revision != s.summary.revision || seen.digest != s.summary.digest {
   		set_store_error(out, .Stale, .Validate)
   		return
   	}
   	v: View
   	v.identity, v.revision, v.digest = s.identity, seen.revision, seen.digest
   	v.has_snapshot, v.snapshot, v.snapshot_n = true, s.cat_snap, s.cat_snap_n
   	v.terminal, v.has_terminal = seen.terminal, seen.terminal.cause != .None
   	if v.has_terminal {v.used, v.highest_attempt = seen.terminal.used, seen.terminal.highest_attempt} // not in the trial
   	if wait.pending && !v.has_terminal {
   		v.has_pending, v.pending_key, v.pending_revision = true, wait.key, wait.revision
   	}
   	out.view = v
   	out.kind = .View_Report
   }
   ```

   `has_plan` stays false. Add the `// lifetime:` comment for `wait`, which `st.committed` borrows for the call.
4. `execute_reopen`: directly after compilation, when `acode == "invalid_input"` and
   `summary_allowed(s)`, call `fill_summary` and return. Every other code still goes to `structural`.
   Before `check_admitted_pin`, when `summary_allowed(s) && inputs_differ(s)`, do the same. Both places
   come after the source digest comparison; do not move them up.
5. Call `status_summary` in `default_session_darwin.odin:153` and `appscreens/runs/store_darwin.odin:65`.
   Leave the three callers in `odin/tui` alone.
6. `admin_darwin.odin:60`: `if alloc_err != nil || len(buffer) != limit {return {}, .Store_Unavailable}`.
   `store_darwin.odin`, `work_open`: `if err != nil || len(buffer) != ARENA_BYTES {return false}`.
7. `profile.odin`, `profile_test.odin`, `tests/launch_profiles/sources.py` and
   `noko-model-discovery.md:715`: rename `HISTORICAL_CLAUDE_MODEL_SHA256` to `HISTORICAL_V1_MODEL_SHA256`.
   The value stays. Do not touch `names_check.py`.
8. `timeline/reader.odin:264`: compute the digest always, then
   `trusted := digest == entry.output.hash`, `when MUTANT == "trust_output" {trusted = true}`,
   `if !trusted {return .Damaged}`.

**Tests in Odin**

9. `engine_darwin_test.odin`: add `kill_after_record`, which waits up to 30 s until `number_of` of the
   path in `data` is above 1 and then calls `OS_PROBE.kill`. Run the stuck case with `OS_PROBE` changed
   in `data` and `kill` only, and keep the deadline of 500 ms. Assert first that a number was recorded,
   then that `kill(number, .NONE)` fails with the old message.
10. `service_darwin_test.odin`: give `expect_search` the words between alias and index. For `c` in
    `NEXT_JOB` the exact prefix is `SEARCH c EXISTS USING INDEX specialist_continuations_task (`. For all
    others it stays `SEARCH <alias> USING `. Do not accept either form for one alias.
11. `flows_test.odin:1979`: add `"integrity":{"algorithm":"sha256","format":"noko-pkg-sha256-v1","digest":D}`
    with D = `sha256:0561a0d3cf45a3c30639a70ea12e09b7554a5d462c560a3a65a42f34ed672143` for `a` and
    `sha256:c1815ce8ffdf41e49fd1f23d346f5a3698bdd39b09fba7f76766eae04d71a98d` for `b`.

**Checks in Python**

12. `container_steps/check.py:44`: `PYTHON` is `sys.executable` when that has no white space. Otherwise it
    is a symbolic link to it in a `private_scratch(..., plain=True)` directory. Do not start the engine
    through `/bin/sh`: that adds variables to the recorded environment. Keep the exit at line 809.
    `step_combinations` gets the value from there.
13. `loop_ops/cli_cases.py`: policy gates `review` on `start`, `late` on `mid`, `ghost` on `absent`. Children
    6 and 7 use `--from-step start` and gate `review`, and their lineage also has form `empty` and step `0`.
    Add `refused(["--from-step", "mid"], "rerun_unsupported_carry")` and the same for gate `late`. The
    other refusals of that function stay.
14. `graphql_session_manager/e2e.py`:
    * the second fan-out is `{"items": ["one", "two"], "concurrency": 1}`; the script rule for `one` in a
      world with waves is `{"action": "stall"}`;
    * `advance` starts `workflow continue` in its own session, waits up to 30 s for the `launch-*` mark of
      the stalled agent, kills the owner and then that agent, and reaps the owner. Assert that the
      revision moved and that `terminal` is null. End both programs on every path;
    * the text send expects `"managerSessionId": ""`; the keyed sends keep `"m"`;
    * the inbox query orders by `rowid`. Add the exact rows of `SELECT manager, ord, publication FROM inbox
      ORDER BY manager, ord`: m 1, 2, 3, 4, 6 and n 1.
15. `claude_fixture.py`: action `error_result` emits `INIT` and then the result frame with `subtype`
    `error_during_execution` and `is_error` true.
    `research_mesh/check.py`, `r3`: run both `error_result` (`research drone failed: FailedError: `) and
    `exit` with 7 (`research drone failed: Unknown: outcome_unknown`). Each keeps the checks for one row
    and no thread. `research_mesh/check.py` and `mutations.py` place their run directory with
    `private_scratch(sys.argv[1])` when the given place is not private.
16. `adapters_test.py:2251`: the stand-in gets `drain`, which records its call and returns 0. Assert that it
    was called exactly once for the `models` caller, before `cleanup`.
17. `device_approve/journey.py`, `concurrent`: record start and end of each poll and of each command. Each
    poll is 200, or it is 503 and overlaps a command. Then, for each of 20 rounds, run the command to its
    end and poll 10 times: all 200 polls must be 200. This second part is what tests the clock.
    Change `noko-device-approve.md:311` to say this and to name `refuse_contention`.
18. `workflow_convert/check.py:130`: add `odin/statestep` and `odin/cachepolicy`. The exact list at line 359
    is then `odin/flowplan/{data,git,plugin}.odin: ../datastep`, in this order.
19. JSON inputs: `literal("s", "{}")` before `array-batch` at `data_steps/check.py:213` and
    `dynamic_fanout/check.py:186,407`; `literal("v", "{}")` in `big` of `workflow_calls/check.py`.
    Leave every other `"x"`.
20. `workflow_calls/check.py:138`: rename the parameter `items` to `text`.
21. `command_steps/controls_check.py`: line 157 `report=text` instead of `text=text`, and use `report` in
    the body. Line 2202: add `str(home.root / "release")` as the last argument.
22. `known_faults_runtime/check.py`: judge with `transcripts.unit_verdict`. `passes` wants the exact count
    and no failure. `rejects` gets the number of selected tests and the names that must fail. The needle
    `"1 test failed"` goes away because the verdict now checks it. Keep the other needles and the memory
    words. For sibling checks that search the plural sentence (`graphql_definition_contracts`,
    `hook_intake`, `rerun_evidence/native.py`, `review_skip`, `service_manifest/gate.py`), look whether any
    call selects one test, and change only those.
23. `private_scratch.py`: add `plain`, with a case and a control in `tests/known_faults_tools/check.py` and
    `mutations.py`, which test this module today.

**mise.toml**

24. `verify:delegate-agents`: add `-keep-executable` to the `odin test "odin/$package"` line.
25. `verify:workflow-copy`: run the last test through
    `python -B scripts/private_fixture.py --log "$RAVEN_RUN_DIR/copy-cmd-$mode.log" --tests 1 -- odin test ...`
    with the same options. It checks the exit and the count, so the `grep` goes away.
26. `verify:cli-package`: the case and mutation directories of `check.py` and `mutations.py` come from
    `private_scratch(..., plain=True)`. The archives, the products and `$fixtures` stay. Keep
    `is_relative_to(WORK)`. Never read or write the real prefix, cache or taps.
27. `verify:dynamic-fanout` and `verify:workflow-calls`: remove `--forbid odin/flowplan` from the `odin/flowrun`
    line and, in the first, from the `odin/runstate` line. Keep every other word. After those lines add:

    ```sh
    # flowgraph reads both formats and brings flowplan in. Neither package may import it.
    if grep -nE '^import .*"\.\./flowplan(/[^"]*)?"' odin/flowrun/*.odin odin/runstate/*.odin; then
      echo "flowrun and runstate reach the plan format only through flowgraph"; exit 1
    fi
    ```

    Show once that it fails when such an import is added in a private copy.
28. Leave `verify:container-steps` and `[tasks.test]` as they are.

**Open question to settle**

29. workflow-calls M6. Run the control alone three times and read the driver's timing. If the child has
    already ended when the report is made, hold it: the case must release the child only after the root
    has decided to stop. If another join always runs first, name it in this document and leave the control
    red. Do not delete the control or change its text to make it pass.

**Finish**

30. `python3 -B <shared>/odin-safety/check.py --base 3fc3e23`, then `verify:safety`, `verify:packages`,
    `verify:check-modes`, then all gate tasks. For each, record the exit status and the log path.

## 12. Order with the other slices

These gate tasks cannot pass from this slice alone:

| Task | Waits for |
| --- | --- |
| events-emit-serve | noko-p3-commands |
| workflow-copy, workflow-convert (through `verify:documents-host`) | noko-p3-commands |
| git-steps, step-combinations | noko-p3-proofs |
| dynamic-fanout, workflow-calls | noko-p3-proofs; workflow-calls also needs instruction 29 |
| device-approve (not a gate task) | noko-p3-proofs |

Report them as red until then. `step-combinations` stops at its proof, so its later stages were never seen.

## 13. Left open and not verified

* No repair was run inside the checkout or through its complete task, except as listed: the scripts of
  cli-package ran whole with other directories, and `workflow_convert/check.py` ran whole with its two
  changed lines.
* The summary was tried with a finished run only. Cancelled, parked, overridden-default and damaged
  runs come from reading the code. Section 9 makes each a test.
* Not run after a repair: the mutation controls of research-mesh, delegate-agents, app-runs (other than
  `trust_output`), app-workflows, known-faults-runtime, data-steps and graphql-session-manager-cli, and
  the parts of specialist-serve after `verify:verdicts`. More faults may be hidden there.
* The app's Runs page shows no step count and no question text for a waiting run with parameters.
  Showing them needs the inputs in the run folder, which is a change of the store format.
* `mem.nil_allocator()` reports no error, so other `if err != nil` checks have the gap of 8a. Real
  allocators report one. No sweep is planned.

Passed at the base: `verify:safety` (46 tests), `verify:packages`, `verify:legacy-profile`,
`verify:full-access`.

## 14. Gekko gaps

None. No Metal or window code is touched, and no code duplicated between Emaki and Bukko was found in
the files read. The search did not cover those two repositories.
