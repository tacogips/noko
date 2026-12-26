# noko-p3-events: repair the event, run and step checks of the first full build

## Integration at `60c86545b313988abfca8db3a569172cadbeef0b`

The parallel events result is prepared and unaccepted. Its early design
review approved the independent work with no findings. Local design review
of `c5ddb840` raised two P1 findings. Section 11 item 4 fixes the ordering
specification and sections 2.7, 8 and 11 include the lock probe repair.
The preliminary implementation patch passes
`git apply --check`. Reuse its 17 files for rows 2, 8a, 8b and 11 with
the refinements below. It supplies no integration verdict.

Since the preliminary base only three scoped inputs changed. Preserve
ordinary catalog cancellation verification in `execute.odin:1831–1898`
(503e836c), distinct from status reopening. Keep the parenthesized Quint
control at `tests/device_approve/check.py:35` (19c52920). Rebase task edits
on the current mise.toml lines in §11. Commands (60c86545), verdicts
(471104f9) and proofs (19c52920) are merged. Recheck their consumers.
Row 7b belongs to verdicts alone. No submodule change is indicated.

Sections 1–2 record original failures at `3fc3e23` and historical trials.
“Seen” and “trial” refer to that investigation only. Sections 8–12 govern
implementation and verification here. Both need independent review.

## 1. Verdicts

| # | Task and failure | Wrong side | Caused by | Evidence |
| --- | --- | --- | --- | --- |
| 1a | container-steps: `the timed out leader stayed` | check | `9e00934` | read; trial 11 of 11, also with a deadline of 1 ns |
| 1b | container-steps: the fake engine needs a Python path without spaces | check | `e0fb96f` | trial: all stages and 11 controls pass |
| 2 | schedules: the first run never ends | **product** | `a89b738` (recompile without inputs), used by lists since `0f4a03d` | seen; trial: `completed` |
| 3 | events-emit-serve: `payloads_past_the_reader_limit` | owned by noko-p3-commands | `db4ef44` | historical failure, rerun merged reader |
| 4 | loop-ops: `rerun_unsupported_carry` | check | rule `73afec2` | trial |
| 5a | graphql-session-manager-cli: `invalid_plan`, then `confirmed receipt unavailable` | check | rule `15d7d38` | trial |
| 5b | the same: `text send` | check | `a89b738` | trial |
| 5c | the same: `inbox order` | check | `a89b738` | trial |
| 6a | research-mesh: 12 times `research host binding unavailable` | check (place of the fixtures) | `0cd28e3` | trial |
| 6b | research-mesh R3, hidden behind 6a | check | `0cd28e3` | trial |
| 7a | specialist-serve: `c through specialist_continuations_task: false` | check | `a378c16` | query plan printed |
| 7b | specialist-serve: 4 errors in `verify:verdicts` | check | `541cb37` | trial |
| 7c | specialist-serve lock probe | check, included in this slice | `odin/specialisthost/admit_darwin_test.odin:70–79` | integrated baseline below |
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
| 12i | git-steps, step-combinations | owned by noko-p3-proofs | reserved name `next`; `StepGrant.lean:81` | historical failures, rerun both |
| 13 | cli-package: `<volume with a space>` | check (place of the fixtures) | mise task | trial: 14 cases, 7 controls |
| 11b | custom-models after rename | check | sibling lookup at `tests/custom_models/check.py:35–37` | preliminary result, item 31 |
| 12j | git-steps and research-mesh mirrors | check | missing examples | item 30 |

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

S3 reads session show at `tests/schedules/check.py:216–217,353` and S4
uses the same route at line 368. The original trial found a finished run in
the journal, receipt and log. `noko session show 1` says `unreadable`.

1. `session_row` (`odin/cmd/noko/default_session_darwin.odin:153`) calls `runhost.status_snapshot`
   (`odin/runhost/main_darwin.odin`), as `odin/appscreens/runs/store_darwin.odin:65` does.
2. `execute_reopen` (`odin/runhost/execute.odin`) verifies the binding, the journal and the digest
   of the frozen source. For a catalog run it then compiles that source again with the inputs of
   the *request*: `admit_source_inputs(source_buf[:sn], input_view(&s.req.inputs), true, s.a)`.
3. A list has no inputs to give. A workflow with a required parameter gives `invalid_input` (seen).
   An overridden default compiles to another instance. `read_catalog_binding`
   (`catalog_reopen_darwin.odin:50–54`) returns Plan_1 and the frozen pin.
   `check_admitted_pin` (`admit_pin_darwin.odin:66–74`) rejects the different
   instance as Corrupt before `catalog_reopen_matches` can run.

Finished runs with missing required values or a different default instance are unreadable in `session list`, `show`,
`latest`, in the TUI pages that use `session_row`, and on the app's Runs page.

### 2.3 events-emit-serve

`payloads_past_the_reader_limit` gets "not parsed" where it wants `Too_Large`. Commands fixed
`odin/cmd/noko/events_emit_serve_darwin_test.odin:490`. The third positional
argument controls depth, while the node budget is checked at
`odin/eventsserve/json.odin:212,286`. Preserve the named max_nodes argument,
largest accepted receipt and over-limit refusal.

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

`verify:verdicts` runs first and formerly had its own fault. `541cb37` made `tests/graphql_models/check.py:333`
call `lp.drain()`. The old stand-in lacked `drain`. The merged fixture defines it at `tests/adapters_test.py:2244` and installs it at 2267. The `FAIL` lines
about refused connections and D16 above it belong to passing controls. `verify:research-mesh` and
`verify:delegate-agents` depend on `verify:verdicts` too.

**7c. Preserve the failed BEGIN diagnostic.** The integrated native
suite also failed `a_creator_close_cannot_drop_a_later_writers_lock`.
At `odin/specialisthost/admit_darwin_test.odin:72` one SQLite shell
argument submits both BEGIN IMMEDIATE and ROLLBACK. Line 78 saw only
“cannot rollback - no transaction is active”. A rollback without a
transaction cannot prove why BEGIN failed. Do not accept this text as
evidence of a lock. The product gate at `store_darwin.odin:99–101` must
exclude another opener until the creator closes. The later writer must
exclude a second process until release. This result establishes a probe
defect and leaves the product invariant unverified.

Change only the probe to use batch mode with `-bail` and separate SQL arguments
`BEGIN IMMEDIATE;` and `ROLLBACK;` so failure of the first stops the
probe. Require normal process execution, the specific locked diagnostic
during the held phase at 146 and successful BEGIN and ROLLBACK after
unlock and join at 149. Keep both semaphore checks, the close-failure
injection and nil-handle cleanup. A deliberately released writer during
the held probe must fail the exclusion assertion. An unrelated SQL
error must fail the diagnostic assertion. Repeat the same native test
through specialist and matrix. If BEGIN reports another fault, investigate
it and leave the gate red. The same pattern occurs at `odin/webdevice/local/store_darwin_test.odin:177`,
`odin/meshstore/store_darwin_test.odin:845` and
`odin/research/store/store_darwin_test.odin:629`. Check the corresponding
device and research gates without assuming those probes failed.

### 2.8 device-approve

`mem.nil_allocator()` returns nil and **no error**, and so does `make`. `devices`
(`odin/webdevice/local/admin_darwin.odin:60`) looks only at the error and returns an empty list as a
success. With that repaired, the next assertion panics with `Allocation on uninitialized Arena
allocator`: `work_open` (`odin/authusers/local/store_darwin.odin`) has the same gap.

The journey expects 200 for every poll while `noko auth devices` runs. `21cf112` made the server
refuse a contended write at once, on purpose (`refuse_contention`), because one thread serves every
connection. Invariant 7 of `noko-device-approve.md` is narrower: no 503 *because of the clock*.

Proofs repaired the reserved Quint name. Keep all eight replays and the violation control.

### 2.9 workflow-copy and workflow-convert

`workflow_copy_cleanup_failures_are_diagnosed_once` builds its home below `TMPDIR`, which is on the
group-writable volume. `scripts/private_fixture.py` exists for this and passes here.

`tests/workflow_convert/check.py` stages four packages. `odin/flowplan` now also imports
`statestep`, which imports `cachepolicy`. The staged copy is therefore incomplete, and the control
that removes `datastep` sees five missing imports instead of one.

Both tasks also need `verify:documents-host`, which formerly failed in `documents_path_allocation...`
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

Extend the implementation scope by one file for 7c under the completion
workflow's exception for a cause outside the initial file list
(`.riela/workflows/noko-completion-slice/prompts/implement.md:18`).
The failed specialist probe is required work in this slice.

| File | Change |
| --- | --- |
| `odin/runhost/status_summary_darwin.odin` | new |
| `odin/runhost/types.odin`, `main_darwin.odin`, `execute.odin` | field, procedure, read-only route |
| `odin/runhost/profile.odin`, `profile_test.odin` | rename |
| `odin/cmd/noko/default_session_darwin.odin`, `odin/appscreens/runs/store_darwin.odin` | call `status_summary` |
| `odin/webdevice/local/admin_darwin.odin`, `odin/authusers/local/store_darwin.odin` | length checks |
| `odin/appscreens/timeline/reader.odin` | the test switch |
| `odin/appscreens/flows/flows_test.odin`, `odin/containercli/engine_darwin_test.odin`, `odin/specialisthost/service_darwin_test.odin` | tests |
| `odin/specialisthost/admit_darwin_test.odin` | 7c, stop the SQLite probe on the first failed statement |
| `odin/flowrun/tests/claude_fixture.py` | one more action |
| `tests/run_defaults/cli_check.py`, `check.py` and staged test source under `tests/run_defaults/` | summary cases and controls |
| `tests/{container_steps,step_combinations,loop_ops,graphql_session_manager,research_mesh,device_approve,workflow_convert,dynamic_fanout,workflow_calls,data_steps,command_steps,known_faults_runtime,cli_package}` | see section 11 |
| `tests/git_steps/mutations.py`, `tests/research_mesh/mutations.py` | mirror examples before controls |
| `tests/device_approve/{check.py,journey.py,suite/suite_test.odin}` | allocation controls, trace and idle polls |
| `tests/dynamic_fanout/boundary.py`, `tests/cli_package/scratch_check.py` | graph and scratch controls |
| `tests/private_scratch.py`, `tests/launch_profiles/sources.py` | see section 11 |
| `docs/migration/noko-model-discovery.md:715`, `noko-device-approve.md:311` | the new name; the new wording |
| `mise.toml` | workflow-copy, delegate-agents, custom-models, dynamic-fanout and workflow-calls |

## 9. Required evidence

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
| C. `observe_wait` ignores Park | the observer misses the committed Park key and revision in the staged journal test below |
| D. `devices` loses its length check | device-approve suite, `failed_allocations_leave_no_transaction` |
| E. `os_reap` in `probe` is skipped after a timeout | `the timed out leader stayed` |

`tests/run_defaults/check.py:158–166` already runs named controls. Preserve all of them.
Exercise A and B against the extended M and C against the staged Park test, with the unchanged
case count and a specific assertion for each wrong result. For B bypass the digest
guard on the reduced path, including any final recheck, and change a valid literal
without changing JSON syntax. Restore each variant and show green. For D also
independently remove the arena guard. Require the exact failed allocation assertion
or the specific uninitialized-arena panic at that call, never an arbitrary crash.
Add E to the container controls in this slice. Record complete logs for clean, mutated and restored runs.
A failed build, missing edit, timeout or unrelated assertion kills no mutant.

**Row 2 regression matrix.** Extend `tests/run_defaults/cli_check.py:463` in
separate private boxes so existing numbering and refusals remain exact. Read each
settled run through list and show, and check latest when it is newest. Derive the expected
ID/version from import, the end from the fixture result and the wait from the
committed Park. For cancellation adapt case O (lines 517–539) to a parameterized
agent plan. Wait for the fixture launch and running state, signal the owner,
require exit 130 and cancelled. Include a default overridden at import and
run, an unmodified default and a parameterless plan. Compare full reports for the last two against status_snapshot. Check the
reduced view in a staged runhost package test under `tests/run_defaults/`.
Require terminal counters and absent plan details. In the staged test copy
use the real runhost verifier and compare a reduced journal projection with
the full pinned file report for the Park case below. Stage the test only under
the temporary package, leaving the checkout's runhost test count unchanged. Keep direct status without required
inputs refused. For the supplied-input comparison use the existing
`resume --param p=x` request on an already settled run with a receipt.
Assert no writes around that call as well. Status has no such parameter
option. Count admissions in the staged copy only.

**Park is a separate fixture.** `odin/catalog/candidate.odin:26–31` refuses
typed questions. Keep `typed_question_definition_is_refused_before_storage`
green. A catalog import with a question cannot supply the proposed CLI fixture.
Use the preliminary frozen `noko-local-v1` file binding with one serial boolean question, an offline agent
and a private numbered store. Assert waiting through the normal full reader.
Run the same `st.committed` observer used by the reduced view against this
journal in the staged package test. Compare the exact Park key and revision
with the full view. On separate runs commit true and false answers and verify
no pending state, including after terminal cancellation. Compare trees around
reads only, separating deliberate transitions. Also unit-test the fold with
a nil header, Park, unrelated records and each Answer. This exercises C even
though the real catalog rejects that source. The ordering comes from
`odin/runstate/wait.odin:6–12` and `transition.odin:332–335`. Keep the ordinary
source compiler and the catalog admission rule intact.

For each of binding, snapshot, instance, source and committed journal independently
damage one byte in a fresh copy. Expect unreadable, also for a missing permanent
lock. Hold the lock externally for busy (shown as running by the session list). Compare the recursive inventory, types,
mode, size, mtime and file bytes before and after **each** read, including damaged
copies. No new lock, receipt, journal, directory or result. Check stale head and
read errors publish no view. A staged test-only admission trap on the required case
must remain uncalled. Run the unchanged schedule and events-agent consumers later.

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

Integrate items 1–7 from the preliminary work. Complete the remaining
items here except the merged item 16. Use §12 for all runs.

**Product**

1. `types.odin`, `Request`: add `summary: bool, // Status only: allow the reduced view of a catalog run`.
2. `main_darwin.odin`: add `status_summary`. It is `status_snapshot` with `req.summary = true` before
   `execute`. Put the shared part in one private procedure.
3. New `status_summary_darwin.odin`. Retain these helpers from the earlier trial with the guards in item 4:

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
       header, seen, status := st.committed(s.root_fd, s.identity.run_id, nil, nil, observe_wait, &wait)
   	if status.reason != .None {
   		set_store_error(out, status.reason, status.phase)
   		return
   	}
       if header != s.header || seen.identity != s.identity || seen.revision != s.summary.revision || seen.digest != s.summary.digest {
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
4. In `execute.odin:1130–1140` use only `acquire_existing_owner` for summary
   status. Propagate Missing and Busy unchanged. No creation fallback. Keep all
   binding, manifest, pin and journal checks at 1274–1371. The catalog policy
   binds the snapshot, definition and instance (`catalog_reopen_darwin.odin:31–59`).
   After the frozen source hash at 1384 and **before** admission at 1395, for
   `summary_allowed` decode the snapshot and use `fpl.declared_parameters`
   (`flowplan/workflow.odin:80`) on the verified slice with a local 64-entry
   array. This schema scan includes inherited declarations and binds nothing.
   Fail closed on decode, limit, allocation or schema error. If any declaration
   is required, zero and free the source once, fill the summary and return.
   Do not catch `invalid_input` after a failed compilation. That diagnostic
   groups multiple errors (`admit.odin:118–128`).

   With no required values use normal admission and propagate all errors.
   After the Plan_1 ceiling guard and **immediately before the call to
   `check_admitted_pin(info, pin, &s.admitted)`**, insert the following
   branch, as in the preliminary patch. At `c5ddb840` the ceiling guard
   ends at execute.odin:1418, the pin check starts at 1419 and the catalog
   match starts at 1423. Use the call as the insertion anchor.

   ```odin
   if summary_allowed(s) && inputs_differ(s) {
       fill_summary(s, out)
       return
   }
   ```

   Leave both checks unchanged on fallthrough, including equal instances,
   supplied inputs and all non-summary requests. Preserve cleanup of the
   admitted handle. In case M, moving this branch after the pin check must
   make the overridden-default run unreadable. With the correct order
   require completed, a reduced view matching the supplied-input terminal
   evidence and an unchanged tree. An unmodified default keeps full replay.
   The catalog policy decoder already rejects monitored headers
   (`catalog_binding.odin:117,177`). Preserve that check and full verification
   on the monitored path.
   Preserve normal handling for other binding types and all authority paths.
   Compare the committed header as well as the head triple before publishing.
   Ignore the nil revision-one record, clear Park on Answer and suppress any
   pending state on terminal. A reduced view certifies journal structure and
   frozen commitments only. It cannot certify plan replay or grant an action.
5. Call `status_summary` in `default_session_darwin.odin:153` and `appscreens/runs/store_darwin.odin:65`.
   Leave the three callers in `odin/tui` alone.
6. `admin_darwin.odin:60`: `if alloc_err != nil || len(buffer) != limit {return {}, .Store_Unavailable}`.
   `store_darwin.odin`, `work_open`: `if err != nil || len(buffer) != ARENA_BYTES {return false}`.
   At `store_darwin.odin:97–101` fail before publishing work.buffer or initializing
   the arena. At `admin_darwin.odin:59–64` fail before begin. Keep the successful
   owner and allocator unchanged. Exercise `tests/device_approve/suite/suite_test.odin:496–512`
   with both nil-without-error and an explicit failing allocator. Assert empty
   results and the immediately succeeding normal list and session issue. Keep
   the 12-test count and fatal bad-memory checks.
7. `profile.odin`, `profile_test.odin`, `tests/launch_profiles/sources.py` and
   `noko-model-discovery.md:715`: rename `HISTORICAL_CLAUDE_MODEL_SHA256` to `HISTORICAL_V1_MODEL_SHA256`.
   The value stays. Do not touch `names_check.py`.
   Update declaration, comment and default at 152, 154 and 196, test line 300
   and both exact substitutions at sources.py:33–35. Require one match, the
   pinned historical refusal, a different configured v1 value still launchable,
   and unchanged model discovery, custom models and CLI matrix scanners.
8. `timeline/reader.odin:264`: compute the digest always, then
   `trusted := digest == entry.output.hash`, `when MUTANT == "trust_output" {trusted = true}`,
   `if !trusted {return .Damaged}`.

**Tests in Odin**

9. `engine_darwin_test.odin`: add `kill_after_record`, which waits up to 30 s until `number_of` of the
   path in `data` is above 1 and then calls `OS_PROBE.kill`. Run the stuck case with `OS_PROBE` changed
   in `data` and `kill` only, and keep the deadline of 500 ms. Assert first that a number was recorded,
   then that the recorded PID equals the leader passed to the callback and
   `kill(number, .NONE)` returns ESRCH with the old assertion message. Always
   call the real group kill even on marker timeout. Keep the separate descendant,
   lost-leader and reaping assertions at lines 246–265. Preserve all 11 controls,
   crash recovery, removal after cancellation and timeout, repeatable and
   nonrepeatable restart, failed sweep and deadline-after-kill cases. In the
   staged missing-reap control clean up the zombie after observing the failure.
10. `service_darwin_test.odin`: give `expect_search` the words between alias and index. For `c` in
    `NEXT_JOB` the exact prefix is `SEARCH c EXISTS USING INDEX specialist_continuations_task (`. For all
    others it stays `SEARCH <alias> USING `. Do not accept either form for one alias.
    Capture the complete EXPLAIN rows from this pinned build before changing
    line 709. At line 780 require the task_id equality search. Keep the checks
    for complete traversal, successful finalize, removed index and identical
    measured steps at 200 and 400 history rows (lines 785–798). Reject SCAN,
    another alias or index, and a missing predicate in negative controls.
    For 7c change the command vector at `admit_darwin_test.odin:72` to
    `{"/usr/bin/sqlite3", "-batch", "-bail", "-init", "/dev/null", database, "BEGIN IMMEDIATE;", "ROLLBACK;"}`.
    Keep the assertions at 77–78 and 135–149 and run the two negative
    controls in §2.7. Require both native tests to pass in the same run.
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
14. `graphql_session_manager/e2e.py:114–131,154–159,277–280,337–338`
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
    `research_mesh/check.py:203`, `r3`: run both `error_result` (`research drone failed: FailedError: `) and
    `exit` with 7 (`research drone failed: Unknown: outcome_unknown`). Give each a distinct private case directory and keep exit 1, one row
    and no thread. `research_mesh/check.py` and `mutations.py` place their run directory with
    `private_scratch(sys.argv[1])` when the given place is not private.
16. **Verdicts only, already merged.** At `tests/adapters_test.py:2244–2267` the stand-in has `drain`, which records its call and returns 0. Assert that it
    was called exactly once for the `models` caller, before `cleanup`.
17. `tests/device_approve/journey.py:228–247` and `noko-device-approve.md:311`.
    `webdevice/local/store_darwin.odin:275–298` refuses immediate lock contention
    before reading the clock, while `webhost/device_darwin.odin:130` maps other
    store faults to the same 503. Overlapping process times alone prove nothing.
    Keep the 20 successful commands and 200 concurrent pending polls. Record
    monotonic intervals. To attribute a 503 require overlap **and** a matching
    listener BEGIN IMMEDIATE SQLITE_BUSY result for that request. In a staged
    test build trace the return code immediately at the SQLite call before
    restoring the timeout, keyed by sequential poll number, without secrets or
    changing control flow. Fail on missing or ambiguous evidence, other codes,
    bad bodies or exceptions. On an uninstrumented run an unexplained 503 stays
    red. Exercise a known held writer and post-release success as in
    `a_listener_never_sleeps_on_another_writer` (store_darwin_test.odin:293).
    Separately run the unmodified binary through 20 complete commands each
    followed by 10 idle polls, all 200 with pending body. Retain the stale-clock
    refusal and recovery at suite_test.odin:470. Inject an overlapping clock
    refusal without BUSY and one idle 503. Both must fail. Join on all paths.
18. `workflow_convert/check.py:130`: add `odin/statestep` and `odin/cachepolicy`. The exact list at line 359
    is then `odin/flowplan/{data,git,plugin}.odin: ../datastep`, in this order.
19. JSON inputs: `literal("s", "{}")` before `array-batch` at `data_steps/check.py:213` and
    `dynamic_fanout/check.py:186,407`; `literal("v", "{}")` in `big` of `workflow_calls/check.py`.
    Leave every other `"x"`. For `data_steps/check.py:209–231` the batch
    config supplies a,b,c with size two, bindItems and uniqueBy id. The prior
    non-JSON seed fails before the batch. Require actual batch and gather
    execution, ordered [a,b,c], null context and both counts 3. With [d] in
    the second group require exactly the gather receipt failure. Retain the
    forged case and reject a receipt-bypass mutant and a reversed-order mutant.
    A generic failure or the earlier input error cannot establish either result.
20. `workflow_calls/check.py:138`: rename the parameter `items` and its literal use to `text`. Leave the declaration keyword at 228 and 637 intact. The size seed is at 262.
21. `command_steps/controls_check.py`: line 157 `report=text` instead of `text=text`, and use `report` in
    the body. Line 2202: add `str(home.root / "release")` as the last argument.
22. `known_faults_runtime/check.py:117–137`: judge with `transcripts.unit_verdict`. `passes` wants the exact count
    and no failure. `rejects` gets the number of selected tests and the names that must fail. The needle
    `"1 test failed"` goes away because the verdict now checks it. Keep the other needles and the memory
    words. Report out-of-scope sibling checks that search the plural sentence (`graphql_definition_contracts`,
    `hook_intake`, `rerun_evidence/native.py`, `review_skip`, `service_manifest/gate.py`), if they select one test. Their owners repair them.
23. `tests/private_scratch.py:33–50` gains keyword-only `plain=False`.
    With plain enabled, test every character of the resolved base for
    whitespace before choosing the fallback and again before mkdtemp.
    Always check ownership and mode. Keep defaults, 0700 and exit cleanup.
    In `tests/cli_package/scratch_check.py` use the existing injected runner
    and ancestor predicate with real temporary directories. Cover plain
    success, default acceptance of safe spaces, spaced preferred, unsafe
    preferred, unsafe or spaced fallback including a symlink to a spaced
    base. Mutate each decision separately in a staged helper. Require
    its named control to fail and restore. Run these from the CLI package
    harness. Preserve the known-faults-tools controls outside slice scope.

**mise.toml**

24. `verify:delegate-agents` (line 6153): add `-keep-executable` to the `odin test "odin/$package"` line.
25. `verify:workflow-copy` (line 2069): run the last test through
    `python -B scripts/private_fixture.py --log "$RAVEN_RUN_DIR/copy-cmd-$mode.log" --tests 1 -- odin test ...`
    with the same options. It checks the exit and the count, so the `grep` goes away.
26. `verify:cli-package` (lines 6853–6854): the case and mutation directories of `check.py` and `mutations.py` come from
    `private_scratch(..., plain=True)`. The archives, the products and `$fixtures` stay. Keep
    `is_relative_to(WORK)`. Never read or write the real prefix, cache or taps.
27. At `mise.toml:6409–6410,7130` the transitive ban conflicts with
    `flowrun/window_run.odin:9` and `runstate/dynamic.odin:8` reaching
    `flowcore/plan.odin:17` then `flowgraph/read_view.odin:11`. Keep all
    other require/forbid rules, including the workflowcall ban. Replace only
    those three contradictory flowplan bans with a checked graph boundary.
    Require the existing transitive route and verify that cutting flowgraph
    removes all paths to flowplan. Inspect normalized local import edges in
    the compiled source set, including aliases and tests, rejecting unresolved
    edges. A line grep alone cannot enforce this. Stage a direct import in
    each consumer separately and a bypass through a helper. Require the path
    violation on each, with a compiling clean control. If another route exists,
    document it and leave the gate open pending review.
28. Leave `verify:container-steps` and `[tasks.test]` as they are.

**Integration controls**

29. **M6 remains open until demonstrated.** `tests/workflow_calls/mutations.py:60–62`
    deletes only `call_view_darwin.odin:133`. The PID observed in
    `check.py:300–314` establishes child start, not whether it is still
    settling at row read. Run three isolated traced clean/mutant pairs.
    Use identical staged driver instrumentation on both sides. Record child
    start, SIGINT, root stop decision, pre-commit child barrier, drain entry
    and exit, child terminal publication, row read (lines 92–95,154) and report.
    Also trace coordinator drains at 537, 562 and 599 and actual pool joins.
    Hold the child just before terminal publication. After root stop and
    barrier arrival release on observed terminal drain entry, or if the row
    was sampled first, immediately after that sample. Signal via private pipes
    or markers, never sleeps. Bound every wait and release, kill and reap on
    failure. An earlier join must be traced and allowed to finish. Do not
    force a different product order. Clean must exit 130 with cancelled root
    and child. M6 must still cancel the root but read the nonterminal child
    as interrupted and fail specifically at “the child row is cancelled” in
    every trial. Preserve the original needle, all other controls and process
    checks. Any survivor or earlier covering join stays open with its trace.

30. Before **either** mirror's controls apply commands §10 item 18 in
    `tests/git_steps/mutations.py:28` and `tests/research_mesh/mutations.py:89`.
    Link `examples` beside `vendor` to `ROOT / "examples"` in each staged
    root. Compile the unchanged staged tree first, then require every named
    mutation failure. A missing flowplan #load fixture is a harness failure.

31. **Custom models.** The preliminary run reached a second harness
    failure behind the scanner. Loading discovery by filename at
    `tests/custom_models/check.py:35–37` does not put its directory on
    sys.path for `tests/model_discovery/check.py:33` to import peer.
    At `mise.toml:6264–6265` set command-local
    `PYTHONPATH=tests/model_discovery` for both Python invocations, replacing
    any inherited search path for these commands only. Relative lookup matters
    because `tests/custom_models/mutations.py:65,77–80` runs children from
    TREE with its own copied peer. Require the clean suite, all seven named
    kills including staged T4 and T7 and unchanged scanner. Verify the
    staged peer origin. Removing the path must reproduce the import failure,
    which never counts as a kill.

### Details for the controls

* **8c.** Split journey execution at `tests/device_approve/check.py:168–180`.
  Keep normal approval, refusal, restart, secret and shutdown assertions
  on the stock executable. Use it for the 20 × 10 idle control. Use a fresh
  staged copy of the same listener for the full concurrent journey,
  keeping the command stock. In that listener bracket each poll with
  a per-listener ordinal and one outstanding request. At
  `odin/webdevice/local/sqlite_darwin.odin:112–122` evaluate step once.
  Capture its result for the no-wait BEGIN, record restoration success at
  `store_darwin.odin:278–284`, and write bounded records to a private
  trace outside stdout and stderr. Correlate ordinal, response and writer
  interval. Require exactly the pending body at journey.py:201 or the
  exact service_unavailable code and message envelope at
  `odin/webhost/device_darwin.odin:112–130` with SQLITE_BUSY (5),
  restoration and overlap. Reject SQLITE_LOCKED. A completed BEGIN
  followed by a clock rejection cannot qualify. Check trace completeness,
  actual concurrent overlap, all commands and recovery. Force contention
  separately with a held writer. Preserve all 200 observations even after
  a bad response and reject dropped, duplicated or misattributed results.
* **10a.** Call `tests/dynamic_fanout/boundary.py` from both tasks. Retain
  deps.py checks on the unmodified graph other than the three bans in 27.
  Require flowgraph, flowplan and planhost in the affected closures. The
  allowed graph includes `flowgraph/read_view.odin:12 → planhost/view.odin:9
  → flowplan`. Use the compiler source list as in deps.py:123–133, with
  object and JSON under .raven. Resolve package edges by path components,
  ignoring comments and strings outside import declarations. Check that
  the recovered reachable set matches the local compiler closure. Removing
  flowgraph in memory must disconnect both plan readers. Forbid unexpected
  flowplan subpackages and bypasses including via planhost. Exercise direct
  and helper controls with the same flags. No production import changes.
* **10c.** In the staged driver mark the child cancellation record before
  `st.append` and successful publication after the head swap
  (`odin/runhost/coordinator.odin:163–215`, child frame present). Keep
  root and child markers distinct. Arm the hold before SIGINT. Latch
  drain-entry and post-sample release signals even if they precede
  arrival. A post-sample marker must follow the real receipt read and
  capture its value before rendering. Trace `coordinator.odin:724–725,750,768`,
  pool teardown and the other joins in item 29. Do not move a join,
  simulate a receipt or block the parent until the child finishes. Run
  the existing black-box case and add three independently judged traced
  pairs in `tests/workflow_calls/{check,mutations}.py`. Use the same
  single-edit M6 in each. Preserve complete transcripts and ordered traces
  outside the removed mirrors (command_steps/mutations.py:455–488).
  The cancellation path is `call_host_darwin.odin:241–245` through
  `flowrun/host_darwin.odin:408–411` to the job or process stop.
  Trigger the hold on the decided Stop/Cancel event
  (`runstate/transition.odin:243–265`). Observe actual host_join returns
  in `flowrun/pool_darwin.odin:280–294`. Keep one summary per invocation
  as required by `tests/command_steps/mutations.py:355–407`. Run the three
  pairs as separate indexed controls, each using the original M6 case,
  one compiled driver per phase and distinct evidence files. Require
  the clean case harness to exit 0 and the edited one to exit 1 with
  exactly the child-row failure. The driver itself must exit 130 in both.
  Require three clean ordered reports and three specific wrong rows
  with clean process teardown. One survivor, harness error, prior covering
  join or missing trace keeps the control open.
* **1a, 1b.** In `tests/container_steps/mutations.py` target the failure
  reap at `odin/containercli/engine_darwin.odin:314–315` only for the
  scripted timeout, leaving success and other failures alone. Reap that
  exact PID in test cleanup after the liveness assertion, before the
  lost-leader wait at test line 265. A missing PID cannot kill E.
  `tests/container_steps/mutations.py:19–23` and
  `tests/step_combinations/mutations.py:18–25` must stage
  `tests/private_scratch.py` and `scripts/odin_paths.py` alongside the
  harness if absent. Keep the interpreter link alive for all fake children.
  Exercise a spaced executable and keep the exact environment check.
  At `tests/container_steps/check.py:162–166,448–499` check the exact
  removal name and count and the released PID independently. Unlinking
  a box alone can hide a live guest from guests(). Retain the released
  IDs from the fake engine's marks through teardown, wait for death
  before retiring them and run stop and bounded cleanup in finally even
  on a failed assertion or child timeout. Never signal a recycled PID.
  Stage an rm that unlinks without killing at fake_engine.py:236–248.
  Require the surviving-guest diagnostic before fixture cleanup and
  prove cleanup ends the guest. Keep the expected leftover assertions
  for failed sweep and wrong engine, then stop those guests too.
* **12g.** `odin/datastep/gather.odin:169–220` validates receipt digests
  by branch index before appending selected items in order. The fixture
  selects all three distinct IDs, so the first two and then the singleton
  contribute 2 + 1 to each count. Changing c to d preserves count and
  uniqueness but breaks digest equality. Keep M7 at
  `tests/data_steps/mutations.py:68–71`. Add a separate output reversal
  just before mk_array after validation, requiring the ordered-result
  assertion. Preserve dynamic M8 and both 4097-byte outcomes in
  workflow_calls/check.py:259–275. The ordinary call returns the exact
  bytes and the wave reports result_size with a successful child.
  Restoring the invalid seed must fail before either oracle.
* **12f.** Import tests/transcripts.py explicitly, run its unit controls
  and pass unqualified expected names at check.py:181,188,196 and an
  empty failure set at 177,187,195,201,207. The shared verdict at lines
  16–34 requires a single complete summary, exact status, count and
  failure set, and rejects bad memory. Preserve the hook diagnostic.
* **12j.** The missing load is `odin/flowplan/graph_test.odin:22`
  (also schema_test.odin:22). The general command mirror already copies
  examples at mutations.py:84. The git and research mirrors are independent.
  Add both links before either gate. For research, build the unedited
  mirror before applying edits at mutations.py:89–94. Retain clean single
  tests and the CLI and mutation verdicts.
* **13.** Keep the CLI package task arguments. At
  `tests/cli_package/check.py:598–601` and `mutations.py:132–136`
  retain the absent-or-empty check on requested directories. Use
  `private_scratch(requested, plain=True)` inside each owning Python
  process for the actual roots. Preserve the containment assertion at
  check.py:410, 14 cases and seven controls. Run scratch controls once
  outside staged cases.

## 12. Order and commands

Keep release flags unset. Use the checked-in mode helpers, fatal bad memory,
private homes, offline doubles, no real credentials and offscreen app tests.
Resolve `root=$(python3 -B scripts/odin_paths.py)` before any HOME change.
The foreground runner owns per-job scratch, limits and tool caches.
Use only odin check for standalone vetting. Keep all runtime builds,
dependency exports, proofs, witnesses, replays and mutation controls.

Integrate both mirrors and preliminary work first. Recheck 7b through
verdicts, 7a and 7c through specialist and matrix, 2 through schedules and
events-agents, 11 through launch profiles and CLI matrix. Include all
deferred proof consumers. Run from the clean implementation commit.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 2 --report ".raven/completion/events-$(git rev-parse HEAD)-$$.json" verify:app-runs verify:app-workflows verify:cli-package verify:command-steps verify:container-steps verify:custom-models verify:data-steps verify:delegate-agents verify:dynamic-fanout verify:events-emit-serve verify:full-access verify:git-steps verify:graphql-session-manager-cli verify:known-faults-runtime verify:legacy-profile verify:loop-ops verify:model-discovery verify:research-mesh verify:schedules verify:specialist-serve verify:step-combinations verify:workflow-calls verify:workflow-convert verify:workflow-copy verify:device-approve verify:matrix verify:events-agents verify:cli-matrix verify:verdicts verify:run-defaults test:launch-profiles test:runhost verify:safety verify:packages verify:check-modes
status=$?
printf 'runner exit %s\n' "$status"
exit "$status"
```

Require finished=true, dirty=false, matching commit, runnerExit and shell
exit 0, and a complete log and exit 0 per task and prerequisite, including
builds.log for packages. Save the report and inner logs with their paths
and statuses even on failure. No interrupted, skipped or incomplete run
counts. Require independent review of the same commit.

### Integrated baseline, before implementation

The foreground runner started with a clean tree at `60c86545b313988abfca8db3a569172cadbeef0b`.
The final shell and runner exit was 1. The finished report is
`.raven/completion/events-design-base.json`. This targeted run checked
merged inputs. It did not run either unrepaired mirror or accept any
preliminary change.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 2 --report .raven/completion/events-design-base.json verify:device-approve verify:custom-models verify:schedules verify:specialist-serve verify:workflow-calls verify:dynamic-fanout
```

| Task | Exit | Complete log |
| --- | ---: | --- |
| `verify:custom-models` | 1 | `/Volumes/NVME 4TB/builds/raven/r1-noko-p3-events-a09afe92b4d028f9/checks.zylvdvu2/verify-custom-models.log` |
| `verify:device-approve` | 1 | `/Volumes/NVME 4TB/builds/raven/r1-noko-p3-events-a09afe92b4d028f9/checks.zylvdvu2/verify-device-approve.log` |
| `verify:dynamic-fanout` | 1 | `/Volumes/NVME 4TB/builds/raven/r1-noko-p3-events-a09afe92b4d028f9/checks.zylvdvu2/verify-dynamic-fanout.log` |
| `verify:packages` | 0 | `/Volumes/NVME 4TB/builds/raven/r1-noko-p3-events-a09afe92b4d028f9/checks.zylvdvu2/builds.log` |
| `verify:schedules` | 1 | `/Volumes/NVME 4TB/builds/raven/r1-noko-p3-events-a09afe92b4d028f9/checks.zylvdvu2/verify-schedules.log` |
| `verify:specialist-serve` | 1 | `/Volumes/NVME 4TB/builds/raven/r1-noko-p3-events-a09afe92b4d028f9/checks.zylvdvu2/verify-specialist-serve.log` |
| `verify:verdicts` | 0 | `/Volumes/NVME 4TB/builds/raven/r1-noko-p3-events-a09afe92b4d028f9/checks.zylvdvu2/verify-verdicts.log` |
| `verify:workflow-calls` | 1 | `/Volumes/NVME 4TB/builds/raven/r1-noko-p3-events-a09afe92b4d028f9/checks.zylvdvu2/verify-workflow-calls.log` |

* Packages and verdicts passed. Verdicts completed 44 tests and two
  87-test adapter runs. Row 7b needs no edit.
* Custom models stopped at profile.odin:154. The peer failure is from
  preliminary evidence only. Schedules timed out at S3 line 353 before S4.
* The device Quint check, witnesses, violation control and replay ran
  successfully. Under `.raven/device-approve-logs.a5pdidnw/`,
  `04-suite-none.log` (exit 1) shows None at line 503, the arena panic
  at read_store:179 and 659 bytes leaked. Require zero leaks after repair.
  `26-journey.log` (exit 1) shows only the aggregate failure at 247.
  It cannot establish contention for a single request.
* Both graph gates stopped at forbidden odin/flowplan. They did not
  exercise the deferred proofs or M6. Its historical survivor remains open.
* Specialist failed two of 34 native tests, rows 7a and 7c. The native
  command exited 1 with complete log
  `/Volumes/NVME 4TB/builds/raven/r1-noko-p3-events-a09afe92b4d028f9/run.7c16b3aaf39ab195/specialist-lifecycle/03-native-specialisthost-none.log`.
  The current failure records the unmatched index twice. The full
  EXPLAIN row in §2.7 comes from the prior investigation. Capture it
  again before adopting the matcher.

## 13. Original trial limits at 3fc3e23

* No repair was run inside the checkout or through its complete task, except as listed: the scripts of
  cli-package ran whole with other directories, and `workflow_convert/check.py` ran whole with its two
  changed lines.
* The summary was tried with a finished run only. Cancelled, parked, overridden-default and damaged
  runs come from reading the code. Section 9 makes each a test.
* Not run after a repair: the mutation controls of research-mesh, delegate-agents, app-runs (other than
  `trust_output`), app-workflows, known-faults-runtime, data-steps and graphql-session-manager-cli, and
  the parts of specialist-serve after `verify:verdicts`. More faults may be hidden there.
* The reduced view cannot reconstruct a question prompt or nonterminal step
  count. The current catalog refuses typed questions as described in section 9.
* `mem.nil_allocator()` reports no error, so other `if err != nil` checks have the gap of 8a. Real
  allocators report one. No sweep is planned.

Passed at the base: `verify:safety` (46 tests), `verify:packages`, `verify:legacy-profile`,
`verify:full-access`.

## 14. Gekko gaps

None. No Metal or window code is touched, and no code duplicated between Emaki and Bukko was found in
the files read. The search did not cover those two repositories.
