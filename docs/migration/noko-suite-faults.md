# Noko suite faults

Design for slice `noko-suite-faults`, base commit `a7b0d28`. It repairs five checks that
fail on the base commit, and one product crash found behind the fourth.

Every edit below was tried in a scratch copy of the checkout. The complete diff is
`prototype.patch` in the slice's notes directory, and `design-logs/` holds the output. The
patch applies to the base commit. The checkout itself holds only this document.

## 1. Verdicts

| # | Task | Wrong side | Evidence |
| --- | --- | --- | --- |
| 1 | `test:agentusage` | test | `foreign` is an Odin keyword. After the rename the whole settlement gate passes, with all six mutants killed. Nothing else was hiding. |
| 2 | `verify:work-operator` | replay and model | `decide` dispatches five commands that the replay cannot name and the model does not cover. The product is right. |
| 3 | `verify:graphql-events` | test | The byte offsets are correct. The test's list of kinds that carry a ticket is out of date. |
| 4 | `verify:memory-history` | test | A snapshot delivery belongs to one operation in its scope. `Conflict` is the specified answer. |
| 4b | `noko memory snapshot list` | **product** | The parser reads past its arguments and the process dies. |
| 5 | `test:launch-profiles` | test | The run has 1500 ms of real time to reach the cut. Under load it does not. |

### 1. Keyword as a name

`tests/agent_usage_settlement/replay/consumer_test.odin:84` declares `foreign`. The file has
never compiled. Rename it to `other_run`, which is what it holds: a key of another run.

### 2. Commands without a name in the replay

`describe` (`odin/workplan/replay/main.odin:162`) lacks `Add_External`, `Remove_Link`,
`Add_Dependency`, `Remove_Dependency` and `Unblock`. All five come out of `decide`
(`odin/workplan/plan.odin:469-474`).

`odin/workplan/model.qnt` stops at operation 12 and covers none of them. Other models reach
the commands from another side: `odin/workboard/tree.qnt` (unlink, depend, undepend and
unblock) and `odin/workboard/external.qnt` (external links). Those replays compare board
state. None compares the command and payload that `decide` returns, so this model and its
replay are extended.

### 3. Events of a question

The hypothesis in the brief is false. For a real parked run, revision 9 is:

    frame: op 7 (park), serial 3 at body[177:181], attempt 3 at body[193:201]
    CLI:   {"revision":"9","kind":"park","serial":"3","attempt":"3",...}
    test:  {"revision":"9","kind":"park","serial":null,"attempt":null,...}

The offsets match the writer: `write_record_body` (`odin/runstore/record_codec.odin:132`)
puts the key at 97, so serial is at 177 and attempt at 193. The frame is still 1088 bytes
with a 1042-byte body. The test calls only operations 1, 2 and 3 keyed
(`tests/graphql_events/check.py:265`). The product also includes park, both answers,
reconcile and loss (`event_row_of`, `odin/runhost/session_events.odin:71`).

The later specification requires this: "Emit keyed park, answer, loss and reconcile rows
with serial and attempt" (`noko-reconcile-reads.md:57`). The product and that text arrived
together in `a89b738`, after the test (`0a6cd07`). `noko-session-events.md:34` still had the
older rule and is corrected.

Failures occur in the true, false and cancel cases, not only in true and cancel. Changing
the list of kinds alone takes 920 conditions from 70 failures to 0.

### 4. One delivery for two operations

There are two separate namespaces:

- A revision delivery (`put`, `update`, `delete`) is unique in the whole database
  (`noko-memory-history.md:79`).
- A snapshot delivery (`capture`, `restore`) is unique in its scope. It is bound to verb, ID,
  expected epoch and expiry, and "a different tuple conflicts" (`noko-memory-snapshots.md:28`).
  Receipts are keyed by scope and delivery (`:38`). "Keep global history deliveries and scoped
  operation deliveries separate" (`noko-memory-retention.md:262-263`).

So a write and a capture may share a delivery. A capture and a restore in one scope may not.
The unit test `changed_delivery_tuple_conflicts` (`odin/memory/snapshot_test.odin:51`) already
requires `Conflict` for exactly this change of verb. `max_length_names_restore` contradicts it.

The other sources do not decide the question. `Snapshot.lean` proves epoch arithmetic only.
`model.qnt` and `retention.qnt` model revision deliveries; there is no Quint model of
snapshots, which `noko-memory-snapshots.md` lists as open. The Rust command
(`a5e62e1a:src/commands/maintenance/memory.rs`) has no delivery ID.

The same mistake is in `tests/memory/snapshot_cli_check.py:201`. That file also calls a capture
with expected epoch 7 a "retry" of one made with epoch 1 (`:191`). Both belong to
`verify:memory-snapshots`, which is not in this slice's gate but fails on the base commit.

### 4b. Crash in the memory command

    $ noko memory snapshot list
    odin/memorycli/parse.odin(249:12) Bounds check failed: 1 is out of range 0..<1

The loop over sub-command names goes on after a match, when `args` has already been
re-based. With one argument left it reads past the end. With more, `snapshot capture list
--store S --scope A` is accepted as a list. Both must be usage errors with exit 2.
`verify:memory-snapshots` has a check for the first form.

### 5. A deadline in real time

`case_safety_only_earlier_run` (`tests/launch_profiles/history_check.py:233`) gives the run
`--deadline-ms 1500`, needs one provider reply inside it, then sleeps 2 seconds. With the fake
provider delayed by 3 seconds the base case fails on an idle machine in the same way: exit 124,
then two resumes that are "not refused".

The case has a second weakness. The current reader refuses any unfinished earlier run, expired
or not. So the case never showed that its record was really expired.

Pinning the writer's clock is not enough. The Claude adapter also has a real-time backstop of
deadline plus one second (`odin/adapter/claude_darwin.odin:30`); with a pinned clock, a
1500 ms deadline and a 3-second provider the run still ended early.

## 2. User journey

1. `noko memory snapshot list` without options prints the usage line and exits 2.
2. A maintainer runs any of the five tasks, on an idle or a busy machine, and gets the same
   result.
3. A maintainer who adds a board command gets a compile error in the replay from
   `verify:packages`, before the long gates start.

No other output, exit status, stored byte or permission changes.

## 3. Invariants

- S1. Every `workboard.Command` variant has its own case in `describe`. No `#partial`.
- S2. For each modelled edit, command name, topic, both identifiers, revision, status, external
  kind and external target equal the model's.
- S3. An external link needs the link grant and carries no second task.
- S4. An event row carries serial and attempt exactly for dispatch, progress, complete, park,
  both answers, reconcile and loss.
- S5. In one scope a snapshot delivery names one tuple. A refused reuse changes no value and no
  epoch.
- S6. `snapshot` takes at most one sub-command. The parser never indexes past its input.
- S7. The result of the expired-run case does not depend on how long the writer takes, up to the
  harness's 60-second hang limit.
- S8. Release builds contain neither the name nor the effect of the new clock control.

## 4. Packages, API and ownership

No package is added and no dependency direction changes. No exported signature changes.

| Package | Change |
| --- | --- |
| `odin/memorycli` | `parse` stops at the first matching sub-command |
| `odin/workplan` | private `depend_command(r: Depend_Req) -> wb.Command` in `mutant.odin`, with the seeded fault `swap_dependency`; production behaviour is unchanged |
| `odin/workplan/replay` | the five commands, four request kinds and the external form of a link |
| `odin/runhost` | driver builds only: `RH_ORIGIN_BACK` and private `cut_origin_before(native, back: u64) -> (start: u64, ok: bool)` |

Ownership: nothing new is allocated for longer than a call, except the environment string that
`cut_init` reads once per driver process, like its neighbours. `depend_command` returns a value
without pointers. The external target in the replay borrows from the constant table `TARGETS`.
There are no new threads, callbacks or descriptors.

### The clock control

`RH_CLOCK=0,0,1,0` already pins a driver's clock to the start of the run. `RH_ORIGIN_BACK=MS`
sets that start `MS` before the real clock. A run with a deadline of `MS` is then expired for
any reader on the real clock as soon as it exists, while its own writer still sees its start.

| Input | Result |
| --- | --- |
| unset | as before |
| zero, malformed, or without `RH_CLOCK` | driver exits 45 |
| real clock not larger than `MS` | driver exits 45; zero would mean a lost clock |
| release build | ignored, name absent from the binary |

The deadline is 120000 ms. That keeps the adapter's backstop (121 s) above the 60-second limit
of `hf.invoke`. It needs a machine that has been up for more than two minutes.

## 5. Model and proof

- Quint `odin/workplan/model.qnt`: operations 23 to 26 with their production ordinals; inputs
  `ext` (0 task link, 1 drone, 2 note) and `tgt`; outputs `xk` and `xt`. Operation 13 stays the
  marker for the initial state. Ten new witnesses, 46 in total. `safe` also requires that only
  `Add_External` has a kind and that `Unblock` carries the requested revision.
- Lean `WorkPlan.lean`: `isEdit` includes 23 to 26. All existing theorems still hold.
- No new model for faults 1, 3, 4, 4b and 5. They change no transition and no arithmetic beyond
  one checked subtraction, which a unit test covers.

Not in this model: the signed handover edits (13 to 19) and the reads 20 to 22. They return
`Signed_Dispatch` or a query, not a board command.

## 6. Files

| File | Change |
| --- | --- |
| `tests/agent_usage_settlement/replay/consumer_test.odin` | rename |
| `odin/workplan/{model.qnt,plan.odin,mutant.odin}`, `proofs/WorkPlan.lean`, `replay/main.odin` | fault 2 |
| `tests/workoperator/check.py` | control `swap_dependency`; exact set of witness traces |
| `tests/graphql_events/check.py` | `KEYED`, by name |
| `odin/runhost/session_events_test.odin` | table of S4 |
| `docs/migration/noko-session-events.md` | current rule |
| `odin/memory/store/snapshot_test.odin`, `tests/memory/snapshot_cli_check.py` | S5 |
| `odin/memorycli/{parse.odin,memorycli_test.odin}` | S6 |
| `odin/runhost/{cuts_darwin.odin,cuts_darwin_test.odin}` | clock control and its test |
| `tests/progress_cuts/check.py` | release build lacks the name; three refused inputs |
| `tests/launch_profiles/{history_check.py,history_fixtures.py}` | fault 5 |
| `mise.toml` | `verify:packages`; the new unit test's name in `verify:progress-cuts` |

## 7. Acceptance

Expected values come from the documents and byte layouts named here, not from product output.

| Test | Expectation and source |
| --- | --- |
| A1 | `settle_success` with another run's key gives `Wrong_Run` and leaves the ledger equal (existing assertion) |
| A2 | 46 witness traces, named exactly as in the model, and 20 seeds replay cleanly |
| A3 | 920 conditions, 0 failures; rows decoded from the journal by the test |
| A4 | S4 for eight kinds with a ticket and five without |
| A5 | restore under the capture's delivery: `Conflict`, value `beta`, epoch 2; under a second 128-byte delivery: `alpha`, one change |
| A6 | `snapshot capture`, `list` and `inspect` alone, and `capture list`: usage error |
| A7 | expired run: real clock at or past start plus deadline, read from binding bytes 96 and 104; both resumes by the product refused, nothing written or launched |
| A8 | same run, not expired: also refused by the product |
| A9 | the writer, which accepts its own record, resumed without a grant: `denied` before the deadline, exit 124 with cause `timeout` after it |

A9 is what proves that the A7 record is expired. No case sleeps.

Mutation controls. Each must fail for the stated reason and pass once restored:

| Control | Must fail | Kind |
| --- | --- | --- |
| M1 `swap_dependency` | native test `every_edit_dispatches_its_own_command` and replay field `cmd` | permanent, in the gate |
| M2 remove one `describe` case | `odin check`: `Unhandled switch case: Unblock` | by hand |
| M3 remove `.Park` from `event_row_of` | A4: "Park carries its ticket" | by hand |
| M4 remove the `break` in `parse` | A6: bounds check | by hand |
| M5 drop `RH_ORIGIN_BACK` from the expired run | A7: not past its deadline | by hand |

### `verify:packages`

The task exists and is already in `[tasks.test] depends`. Keep both. Insert these lines before
the `check-test-tags.py` line and change nothing else in the task:

```toml
  # These two packages are built by their own gate only. Compiling them here reports a broken replay early.
  "python .agents/skills/odin-package-design/scripts/deps.py odin/workplan/replay --require odin/workplan --require vendor/raven/quint-odin --forbid odin/workboard/store",
  "python .agents/skills/odin-package-design/scripts/deps.py tests/agent_usage_settlement/replay --require odin/agentusage --forbid odin/adapter --forbid odin/aicli --forbid odin/flowrun --forbid odin/flowusage",
```

`deps.py` compiles its entry. On the base commit both lines fail with the errors of faults 1
and 2. With the repairs both pass.

## 8. Implementation instructions

1. Read the odin-safety rules. Run `mise run --jobs 2 noko:raven ::: build:hako-sqlite`.
2. Run `git apply --check`, then `git apply`, on `prototype.patch`. Read the whole diff against
   sections 1 to 7. The patch is a proposal: you own the result. If it does not apply, make the
   edits of steps 3 to 9 by hand.
3. Fault 1: rename the variable at its three uses.
4. Fault 2: extend the model, then the replay, then add `depend_command` and the control. In the
   replay, assert at compile time that `Assign` is 13, `Unlink` 23 and `Unblock` 26. Map an
   unknown external target to 99, which the model never produces.
5. Fault 2, gate: compare the set of trace names with the `run ..._run` names in the model.
6. Fault 3: replace the numbers by `KEYED` names. Leave the offsets. Add the native table test.
   Do not touch `session_events.odin`.
7. Fault 4: keep the refused restore as an assertion, then restore with a second maximum-length
   delivery. Apply the same to the CLI check, and retry the capture with its original epoch.
   Do not touch `odin/memory`'s product files.
8. Fault 4b: first add the four unit cases and see them fail, then add `break`.
9. Fault 5: add the clock control with its test and refusals, then rewrite the case with an
   expired and a live run. Delete the sleep. Do not raise a timeout.
10. Update `verify:packages` and the test name list in `verify:progress-cuts`.
11. Run M2 to M5 by hand, one at a time, and restore after each. Record the failing lines.
12. Run the gate, at most two jobs at once:
    `test:agentusage`, `verify:work-operator`, `verify:graphql-events`, `verify:memory-history`,
    `test:launch-profiles`, `verify:check-modes`, `verify:safety`, `verify:packages`. Also run
    `verify:memory-snapshots` and `verify:progress-cuts`, whose files change.
13. Run the five repaired tasks a second time while one other of these tasks runs beside them.
    Note the load average. Do not start more than two jobs to create load.
14. Run the safety check with `--base a7b0d28`.
15. Write `implementation.md` in the notes directory: exit status and log path of each run, the
    results of M2 to M5, and everything that did not run.

## 9. What the design run checked

Run on the scratch copy, macOS arm64, `-o:none`, load average about 24 at the start:

- Settlement gate complete. Static stage of the work-operator gate without its `deps.py` steps,
  with the three controls; its journeys with 303 processes.
- Events gate's Python check: 920 conditions, 0 failures.
- Memory history gate without its `deps.py` steps. Snapshot CLI check against a repaired binary.
- The new launch case alone, 20 checks, with a freshly built writer. An equivalent script also
  passed with the provider delayed by 3 seconds.
- Both new `verify:packages` lines, on the base commit (fail) and on the copy (pass).
- `verify_check_modes.py` and the safety check: 0 findings. M1, M2, M3 and M4 fail as listed.

Not run: any complete mise task, the rest of `test:launch-profiles`, `verify:memory-snapshots`
and `verify:progress-cuts` as tasks, M5, and any `-o:speed` build. The reader and driver in the
launch case were existing binaries from the Google sign-in checkout, not builds of this commit.

## 10. Left open

- `prompt_reject` and `prompt_retry` rows carry no ticket today. No document says whether they
  should. The new table test leaves them out instead of fixing a rule.
- `tests/session_events/check.py:95` and `tests/native_parity/durable.py:131` keep the short list
  of kinds. No question run was found to reach them, so they are correct for their input.
- There is still no Quint model of snapshot operations.
- The signed handover edits stay outside `odin/workplan/model.qnt`.
- `test:catalog` belongs to another workflow. `test:aicli`, `verify:cli-matrix` and
  `verify:catalog-admission` also failed in the full run and were not examined here.

## 11. Gekko gaps

None. The slice has no window, drawing or input code. No duplication between Emaki and Bukko was
seen, because neither is touched.

## 12. Implementation result

Section 9 describes the design run. The implementation applied the design's patch unchanged to the
checkout and ran, all with `-o:none` on a loaded machine:

- Round 1, in pairs: `test:agentusage`, `verify:work-operator`, `verify:graphql-events`,
  `verify:memory-history`, `test:launch-profiles`, `verify:memory-snapshots` and
  `verify:progress-cuts` passed.
- Round 2, two jobs at a time: the five repaired tasks passed again.
- M2 to M5 failed for the stated reasons and passed once restored.

Still open: everything in section 10, the contracts `verify:memory-snapshots` itself reports as
open, and any `-o:speed` build.
