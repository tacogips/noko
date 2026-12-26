# noko-p3-sessions: repair session, handover and prompt checks after the first full run

Completion base `0e1bb7ab678973dfb08faaa6069db1379ceba574`. The handover records this design as approved.
This revision checks it against that base. Neither completion review report exists yet.
All “Seen”, timings and prototype results below are historical observations from the design at
`477e42b`. They give no passing evidence for this checkout. No product checks were run for this design refresh.

The 35-file [scratch patch](patches/noko-p3-sessions.patch) has SHA-256
`fe707222de458f1be1bf06a1e1c790ab4caf57a99a7ba885d7bd55c18637a98a`.
It still fits the source text. Section 9 gives the disposition of its changes. It omits both task edits and most of section 7.

## 1. Verdicts

| # | Failing check | Wrong side | Caused by |
| --- | --- | --- | --- |
| 1a | `verify:task-handover-packets`, `verify:graphql-answer-task`: crash on every parked task | **product** | `a2e9331` reports the header with a nil record; `a89b738` added an observer that reads it |
| 1b | the same, hidden: an open question is reported as out of budget | **product** | `a89b738` compares the clock with a relative budget |
| 1c | the same, hidden: "one committed seed result" | check | `354e3e6` stopped storing literal results, on purpose |
| 2a | `verify:prompt-stress`, `cancel-damaged` | check (race) | `a89b738` |
| 2b | `verify:prompt-stress` always exits 1 | incomplete check, open until §7 passes | `a89b738` |
| 3a | `verify:graphql-session-snapshot`, family run | check | rule of `d14faa7`, enforced by `ef81a12` |
| 3b | the same, hidden: `--stall-seconds 60` | check | `b334cd8` requires stall < deadline |
| 4 | `verify:session-activity-delivery` | check | `a89b738`; never right |
| 5 | `verify:session-handover` | check (fixture) | `a89b738` against the recovery fence of `b622301` |
| 6a | `verify:provider-transport`, build | check (test code) | `607ff73` calls `testing.log`, which does not exist |
| 6b | the same, hidden: 3 refusal tests | check (test code) | `afb2c09`, allocator set in an inner block |
| 7a | `verify:run-identity`, unobserved calls | **product** | `a89b738`, `7b2e026` |
| 7b | the same, path calls outside the store | check, made exact | `a89b738` |
| 8 | `verify:prompt-route`, "nothing to scan" | check | `564aef1` made the speed build optional |
| 9 | `verify:graphql-document`, "unsound construct" | check | the word stands in a comment |
| 10a | `verify:web-bootstrap`, webcli test list | check | `23fa5e7` to `473bf6f` added 17 tests |
| 10b | `verify:configuration-admin`, import | check | `79aa8ae` |
| 10c | `verify:session-directory`, private probe | check | `a89b738`, import alias |
| 10d | the same, hidden: question fixture | check | `a89b738` against the rule of `15d7d38` |
| 10e | `verify:workflow-http` | already repaired by `477e42b` | rerun only |
| 11a | `verify:tui-topics`, 1800 s timeout | check | `96e7e71`: endless test, and an incomplete mirror |
| 11b | `verify:search-index`, 1800 s timeout | check (cost) | `a89b738`, depth 8 search |
| S1 | sibling: `verify:node-catalog` | **product** (seam) | `d813f61`, allocator set in an inner block |
| S2 | sibling: `verify:plugin-exec-acquire` | **product** (seam) | `1e3ea6c`, the same |
| S3 | sibling: `gmailwrite` test `check_refused_forwards` | check | the same pattern |
| S4 | sibling: `verify:tui-list`, mutant build | check | mirror without `examples` |
| S5 | sibling: `verify:graphql-runtime-catalog`, import | check | `79aa8ae`, same as 10b |

This slice owns S1, S2, provider launch and both TUI mirrors. S3 is historical context only. All Gmail work belongs to proofs.

## 2. User journey

A person's task parks on a question. They list the tasks that need them, look one up, see that it can
still be answered, answer it, and later read the finished packet. Today the first step crashes the process,
and without the crash the question would be shown as expired on every machine that has been up for longer than
the budget. After this slice, list, lookup and answer work, and a damaged or stale store is still refused.

## 3. Verified gap and evidence

### 3.1 Task evidence (1a, 1b, 1c)

* `odin/runstore/stream_darwin.odin:35` calls the observer for revision 1 with the header digest and a
  **nil record**. `task_observe` (`odin/runhost/task_evidence_darwin.odin:36`) reads `record.event.op`
  at once. Seen: `EXC_BAD_ACCESS` at address `0x60`, called from `task_evidence` and `task_bind`
  (`task_handover_darwin.odin:279`). Both failing tasks die there.
* `task_evidence_darwin.odin:160` has `now < header.deadline_ms`. `start_ms` is an absolute monotonic
  time and `deadline_ms` a budget from it; every other reader uses `fr.remaining_ms(start, now, budget)`
  (`odin/flowcore/machine.odin:290`). On a machine up for ten days the comparison is always false.
* `tests/task_handover_packets/check.py:687` wants a file that holds the literal's text `go`. Since
  `354e3e6` only agent and command results are files; a literal is replayed from the frozen `source`,
  whose substitution the same test already refuses. See `odin/runhost/coordinator.odin:298–311`,
  where only a payload required by `rs.record_payload` is staged.
* Preserve `tests/task_handover_packets/check.py:301–318,557–606` as the end-to-end regression.
  Require bind, request, seal and lookup success, the exact three parked IDs and question texts,
  unchanged flags after a foreign answer, and true and false answers affecting only their matching
  occurrences on CLI and loopback. Check sealed packet stability, busy refusal during the gated worker,
  and disappearance only on completion. Count exactly two result paths before comparing bytes
  (a dictionary alone collapses duplicates). Hide and restore each separately in a finally block.
  Keep the GraphQL answer task as an independent public-path check.

Prototype: the complete suite prints "implemented cases passed".

### 3.2 Prompt stress (2a, 2b)

Is data damaged? No. The owner marks its provider "ready" and then still commits one record. Seen in six
repeats: the journal grows from 28448 to 31584 bytes and one more `i-*` image appears 3 to 106 ms after the
mark. The test sorts the images and damages the first, which can be an image that no committed record names
yet, so the cancel rightly succeeds. The cancel marker itself is only placed after the whole committed
history was verified. The test must damage an image that the parked head already names, after the owner
came to rest. Prototype: 6 of 6 runs pass.

`mise.toml:3571–3572` ends the task with an unconditional `exit 1` until the eight outstanding observations in
`docs/migration/noko-prompt-stress.md` have assertions. Section 7 defines them.

### 3.3 Snapshot, activity, handover (3, 4, 5)

* `tests/graphql_session_snapshot/check.py:179–182,201–202` violates `odin/runstate/family.odin:90–94` and `odin/runprogress/policy.odin:41`. A family child must start at a pass and may end in a literal. The fixture had it the other way round.
  Behind it, `--stall-seconds 60` with a 60000 ms deadline is a usage error. Prototype: 819 checked,
  0 failures.
* At `tests/session_activity_delivery/check.py:121` the views profile lacks the entire field. The GraphQL library answers an unknown field with `UNKNOWN_FIELD` since its first version `12cc117`. The
  test expected `VALIDATION`. See `vendor/odin-graphql/graphql/tests/single_test.odin:93–95`. The two typed-key cases stay `VALIDATION`. Prototype: 150 checked, 0 failures.
* After a process reopens a live run, the store refuses appends until `runstore.recover` lifts the fence.
  The fixture appended directly at `tests/sessionhandover/fixture/fixture_darwin.odin:143–150`. Only successful revalidation or a committed recovery clears the fence (`odin/runstore/recover_darwin.odin:19–41`). Prototype: consumer ok, 497 checks.

### 3.4 Provider transport and the block-scope fault (6, S1, S2, S3)

An assignment to `context` in Odin ends with the enclosing block. `if cond {context.allocator = X}` therefore
changes nothing after the closing brace. Five places relied on it. `rg 'if [^{]*\{ ?context\.' odin tests`
finds the one-line form; `odin/nodecatalog/local/load_darwin.odin:44` has it over three lines.

| Place | Before | After (prototype) |
| --- | --- | --- |
| `launch_darwin_test.odin:1246`, `:1434` | 3 refusal tests fail | 159 of 159 pass, replay mark seen once |
| `nodecatalog/local/load_darwin.odin:44` | 3 of 6 tests fail, "only 0 faults" | 6 of 6 |
| `pluginexec/local/config_darwin.odin:105` | 1 test fails | 51 of 51 |
| `gmailwrite/receipt_darwin_test.odin:312` | 1 of 31 fails, "scan: 0 refusals" | 31 of 31 |

### 3.5 Run identity (7)

`tests/run_identity/check.py:573–584` checks the calls listed in §9.5. The audit wants every open and stat of the two store packages to go through the counting wrappers. Eight
files call `posix` directly. They are product faults: the zero-open evidence cannot see them. A few calls work on paths
outside the run store and cannot use the directory wrappers. They were red too; the check now
names each by file, exact text and exact count, and nothing else is accepted. Prototype: 105767 checks pass.

### 3.6 Remaining checks (8, 9, 10)

* `tests/prompt_route/check.py:360` expects 5 stores, which is right only with two build modes. The exact
  number is `1 + 2 * modes`.
* `Graphdoc.lean:7` says "No `sorry`, no admits" in a comment. Strip comments first, as the sibling checks
  do. The axiom audit stays and catches a real `sorryAx`.
* `odin/localweb/check.py` lists 8 of the 25 webcli tests. Seen: 25 declared, 25 pass. `tests/local_web/cli.py`
  passes all 9 cases.
* `tests/noko_simulation.py` shadows `scripts/noko_simulation.py` when `tests` is first on the path, and then
  imports itself. Seen: `graphql_admin_configuration` and `graphql_runtime_catalog` fail,
  `graphql_work_control` imports before it adds `tests` and works.
* `tests/session_directory/probe_private/main.odin:8,16–17` and `tests/session_directory/check.py:69–80,405–410` need separate repairs. The compiler names a missing symbol by the import alias, so the probe that aliases `sessiondirectory` as `sd`
  never prints the expected text. Behind it, a question fixture uses a `pass` worker, which
  `odin/flowcore/question.odin:127` refuses. Prototype: 559 conditions, 0 failures.

### 3.7 The two slow tasks (11)

**tui-topics.** See `tests/tui_topics/consumer/consumer_test.odin:214,304–305`, `tests/tui_topics/check.py:36,120,158` and `tests/tui_list/check.py:99`. `desk_sends_once` never ends: its script leaves a draft open, the fake reader then answers `q`
forever, and `q` is text in a draft. The step limit of 3600 s is above the task limit of 1800 s, so it waited
without a useful bound. The model part started one process per seed. A third fault was
hidden: the mutant mirror lacks `examples`, so test builds of imported packages cannot `#load` their fixture.
Prototype: 12 of 12 consumer tests in 27 ms; the mutant `not-alone` is rejected by `desk_sends_once`; 8
distinct traces from one process in 6 s, replayed clean.

**search-index.** Timings from the retained logs of run1:

| Step | Time |
| --- | --- |
| Everything before the seeds | 80 s |
| 20 seeds, one process each | about 100 s |
| `quint-depth8` | 3739 s in the log, not finished; it alone is over the task limit |
| 8 reachability goals | not started in run1; 190 to 340 s each measured by hand |

Measured by hand, depth 8 needs 21 minutes for state 7 and more than 26 minutes for the first conjunct of
state 8. Splitting the step or using sets did not help. It had a limit (1800 s per call), but none that
fits the task. When the task was killed, the checker survived: `scripts/local_quint.py` starts it in its own
session, and nothing ended it.

The proposed verification proves the depth-eight property by **one-step induction** (section 6).

| New step | Measured at load about 50 on 10 cores |
| --- | --- |
| 20 traces of 30 steps from one process | 5 to 18 s |
| 8 goals by simulation | 1 to 5 s each |
| induction step and its control, in parallel | 498 s and 225 s (293 s for the step when it ran alone) |

In the proposed check the induction runs beside all other stages, so the task takes about as long as the longer of the two.
Whether the whole task stays below ten minutes was **not measured**; section 9 specifies the measurement.

## 4. Invariants

1. The observer of a committed stream accepts revision 1 without a record and changes nothing.
2. A question is in budget exactly when `start <= now` and `now - start < budget`, on the same boot, with both
   clocks readable.
3. Every descriptor-relative open, no-follow stat and directory scan covered by the store audit is observed, including failed attempts.
4. A test allocator given through a seam is the allocator that the code below the seam uses.
5. Only a clean, joined provider refusal with a matching Start can park a dispatched turn. A stale delivery changes nothing. Local overflow can park before launch.
6. After any cut the store holds one whole prefix, old or new, and no second start happens.
7. No wait in a check is unbounded, and no owned checker process outlives its check.

## 5. Package boundaries, API, ownership and failure paths

No public API is added or changed. `odin/runhost`, `odin/runstore`, `odin/nodecatalog/local` and
`odin/pluginexec/local` keep their imports. The existing `deps.py` rules of each task stay. New private names:

```odin
// odin/runhost/task_evidence_darwin.odin
@(private) task_in_time :: proc(header: rs.Header, now: u64) -> bool
```

Python: `scripts/local_quint.py` gains `stop_on_signal()`, a context manager for the main thread.

* A non-nil record is borrowed only for the callback. No allocation is added on the evidence path.
* The descriptor of a scan is owned by `fdopendir` after success and closed by the caller after failure, as
  before. `note_scan` only counts and must be the line directly before `fdopendir`.
* `load_config` borrows `env.fault.config_memory`; the caller owns it. Without a fault nothing changes.
* The checker group is owned by `_run`. It ends the group on a timeout, on any exception and after a signal.
* Fixtures that start a thread follow the owner rule: thread data by value, `// lifetime:` for every pointer.

Failure paths: a missing worker result makes a lookup fail `internal` with a null handover. A clock
that cannot be read, or another boot, is out of budget. Refused allocations keep their present reasons.

**Gekko gaps:** none. This slice has no Metal, window, text or input code. No duplicated Emaki and Bukko code was seen.

## 6. Formal work

Lean: nothing new. Retain the existing Lean proofs, axiom audits, Quint witnesses, replay and mutants.

Quint, only `odin/searchindex/model.qnt`. The actions and `safe` do not change. Added are:

* `framedState(s)`: `nextgen >= 1`, `pin >= 0`, all kept generations are in `1 ..< nextgen`; the generations of head,
  pin and open build are kept; an open build has a target of its own generation, is not pinned and is not
  the head.
* `inductive = safe and framedState(cur)`.
* `anywhere` generates arbitrary fixed-shape world, head, pinned view and shadow fields, constrained by
  the frame, with an ordered subset of IDs 1 through 9. Set previous equal to current, input to init,
  status to Ok and visible to empty. This is a projection, not every possible full state.

Proof obligation for replacing the timed-out search at `tests/searchindex/check.py:190–195`.
Check actual `init` at depth zero with `inductive` and require a successful solver verdict.
Check `--init anywhere` at depth one against `inductive`. Both use the existing strict `local_quint.verify` judge.
The projection is sound because `odin/searchindex/model.qnt:50,96–175,202–225` overwrites previous state,
input and status, and clears or recomputes visibility without consulting old visibility. The only prior
fields used in post-state safety are unchanged by projection. Capture and rival append at most one
fresh increasing ID per step. Removal preserves sorted uniqueness. Thus each reachable predecessor
through step seven is represented, and induction implies the original depth-eight safety obligation.
The bound concerns IDs ever assigned, even if cleanup removes them. Make no unbounded claim.
If these dependencies change, re-establish coverage before using the projection.

The mutation removes only the open-build/head inequality in the scratch model. Require an actual
one-step counterexample for `inductive`, with valid initial state. Refuse a failed build, timeout,
missing trace or wrong invariant. The historical prototype used seeded evaluation for the base.
Retain the separate solver base check (historical timing 161 s) and the simulation checks.

The eight goals stay. Each is shown by a concrete simulated trace of at most eight steps, and that trace is
now also replayed through the production decisions. Seen: 28 traces (20 seeds, 8 goals) replay with no
leak or bad free.

## 7. Prompt stress: the eight observations

The eight requirements come from `docs/migration/noko-prompt-stress.md:269–292`. That file is outside
this slice. Track the mapping in `tests/prompt_stress/observations.py` and the table below. Keep
`mise.toml:3571–3572` failing until all eight have executable evidence. Native tests go into
`odin/runhost/prompt_observation_test.odin` (`#+test`, `#+build darwin`). Adapt the prototype's
`turn_open`, `turn_close` and `World`. Separate setup, issue, start, join and settlement so each
intervention occurs at its intended boundary. Read model choices from private configuration, including
the stress grant at `prompt_stress_test.odin:28`. Never copy the prototype's fixed model.
Check both allocations of Session and Report, close partially built hosts on every failure,
publish only fully initialized owners, join before inspecting worker data or freeing the borrowed
clock, and restore replaced files on failure. Use the existing pool and event barriers.

Every case first runs its unmodified control through the same helper, so a refusal cannot come from a broken fixture.

| # | Test | Setup | Expected, derived from the invariants |
| --- | --- | --- | --- |
| 1 | `check.py`: the seven `cut-host-*` cases below, and `cut-reopen` | `cut()` with the driver | exit 42; `run.read` shows exactly the digest named below; repeating the command never starts a second process for one attempt |
| 1 | `check.py` case `fault-sync` | the driver with `RH_FAULT_POINT` | nonzero exit, not 42; no new start; reopen shows the digest named below |
| 2 | `prompt_observation_substituted_authority_is_refused` | before issue replace binding, manifest, source, grant model or host token individually | `prompt_owner_ok` returns false for exactly that part, and restoring the bytes makes both results true again |
| 2 | `prompt_observation_late_callbacks_are_stale` | call `deliver` with the env changed in one field: `slot_generation + 1`, `owner_token + 1`, `key.attempt + 1`, `dispatch_revision + 1` | `.Stale`; head revision and digest unchanged |
| 2 | `prompt_observation_both_turns_use_the_remaining_time` | first turn at start + 1000, repaired turn at deadline - 7000 | `job.turn_ms` is `min(budget - (now - start), 300000)`: 300000, then 7000 |
| 3 | `prompt_observation_only_a_clean_joined_refusal_parks` | prototype rows, plus `Stale_Generation` (env generation + 1) | only `Clean` parks; the stale row commits nothing and leaves the run unparked |
| 4 | `prompt_observation_clock_edges` | `World` at deadline - 1, deadline, deadline + 1, one ms before the start, `now_ok = false`, and a stall of exactly 5000 ms | deadline - 1 begins with `turn_ms` 1; every other invalid clock row begins nothing; a stall ends as `Timeout`, never parked |
| 5 | `prompt_observation_repair_bounds` | parked host; `prompt_host_repair` with one bound changed at a time | table below; a denied row leaves digest, revision and charge unchanged |
| 6 | `prompt_observation_run_and_repair_allocation_failures` | extend the existing sweep helpers for `.Run` and `.Resume` with retry fields and a nonexistent executable | each ordinal from 0 to the first uninjected one runs once and is printed as `ordinal <verb> <n>`; no leak; every selected history reopens; charge is 0 or 1, never 2 |
| 6 | `prompt_observation_cancellation_sweep` | marker before the start, while running, after the join, before settlement | terminal `Cancelled` or the already committed terminal; no new Dispatch after the marker |
| 7 | `check.py` case `receipt-walk` | parked, repaired and completed store | the reader sees one receipt per journal record, revisions 2 to n after the header without a gap, each linked to the digest before it |
| 7 | `check.py` case `sealed-route` | `PATH` and the environment model changed between the run and the repair | argv of start 2 equals argv of start 1 in executable, model, role and effort |
| 8 | `check.py` case `scan-sinks` | for each sink (store file, stdout, stderr, argv record, native log, build log) one copy with a seeded token in every form of `forms()` | the scanner names that sink; the unseeded copy is clean; a log without its last newline is refused |
| 8 | `check.py` case `typed-zero-open` | six malformed typed requests on the driver with `RH_ACCESS_LOG` | the access log holds no open of the store; the valid control holds at least one |

**Cut points (row 1).** Use the existing `history_crash_cut` (`RH_CRASH_POINT`) in `odin/runhost` and `probe_cut`
(`RH_CUT_EXIT`) in `odin/runstore`; both exit 42 and compile away in release builds. `cut()` gets a parameter for the
variable name. All seven cuts run on the **repair of a parked run**, because the first journal selection commits
the retry. That retry only preflights the engine (`prompt_pair.odin:192–211`). The first new engine
image belongs to successor Dispatch (285–304). Thus the image cut already has one charge,
revision parked + 1, no second start and a blocked successor, like `retry-before-dispatch`
at `tests/prompt_stress/check.py:502–535`. Creation of a run selects an image too and would be hit first in a new run.

| Case | Name | Place | Digest afterwards |
| --- | --- | --- | --- |
| `cut-host-image` | `prompt_after_image` | `prompt_host_step`, after `progress_write_same` succeeded | retried, before successor Dispatch |
| `cut-host-pending` | `prompt_pending_synced` | end of `prompt_sync_pending`, before its last return | old |
| `cut-host-renamed` | `select_renamed` | `native_select` (`append_darwin.odin:50`), after `renameat` | new (retried) |
| `cut-host-directory` | `select_directory` | `native_select`, between `fsync(dir)` and `fullsync` | new |
| `cut-host-volume` | `select_volume` | `native_select`, after `fullsync` | new |
| `cut-host-result` | `prompt_after_result` | `prompt_host_step`, after `stage_result` | the last record before the completion; 2 starts |
| `cut-host-lost-ack` | `prompt_after_ack:complete` | new `.Complete` arm of `prompt_cut` | terminal; 2 starts; `resume` reports the history |

Guard all store probes with `when RUNHOST_DRIVER` (`probe_darwin.odin:31`). Use `RH_CRASH_POINT`
for host cuts and `RH_CUT_EXIT` for store cuts. Record the parked view before repair, validate each
selected prefix through production replay, compare revision, phase, charge, terminal and start count,
and require identical digest on a second read and history-only repeat. For old prefixes allow one
fresh repair. Never compare digests of independently timed runs.

Split the `||` in `native_select` into two statements for the middle cut; order and result stay the same. A `.Complete` cut fires at
the first completion of the process, which in a repair is the agent's.

`cut-reopen`: cut one repair at `select_renamed`, then a second identical command at the new `prompt_after_reopen` (end of a
successful `prompt_host_open`), then read. The digest is the same after both cuts, and a third identical command
starts nothing.

`fault-sync` has two parts, with `probe_fault`: `prompt_sync` makes `prompt_sync_pending` return `.IO` before the
native sync, so the old digest stays and the same command later succeeds; `select_sync` makes
`native_select` return `.IO` after the rename, so the outcome is unknown, the command reports it, and a reopen shows the new digest.

**Repair bounds (row 5)**, from `charge_decision` in `odin/runprogress/admission.odin:103`, with limit 4 and ceiling 6:

| Used | Renewed limit | Expected |
| --- | --- | --- |
| 3 | none | allowed, sealed limit 4 |
| 3 | 5 | `Unused_Renewal` |
| 4 | none | `Step_Limit` |
| 4 | 4 | `Bad_Renewal` |
| 4 | 5 | allowed, sealed limit 5 |
| 4 | 6 | allowed at the ceiling, sealed limit 6 |
| 4 | 7 | `Bad_Renewal` |
| 5 | 5 | `Step_Limit` |
| maximum `u64`, one charge | 6 | `Step_Limit`, no wrap to a small number |
| allowance spent | 5 | `Allowance` |
| last attempt used | 5 | `Attempts` |
| no revision room | 5 | `Revisions` |

Rows that no committed history can reach through the native preflight are called on `admit_repair` directly; the test names
them so.

**Evidence required in addition to the prototype**

1. For `busy-cancel-damaged` (`check.py:333–354`), save the image named by the verified parked
   view before spawning repair. Bound `owner_settled` by a monotonic deadline and observe the
   successor Start in selected history while the fake worker is held. A quiet interval or glob order
   cannot establish commitment. Restore bytes, require a successful cancel and marker, release and reap.
   Pending sync failure is before selection (`prompt_store_darwin.odin:119–130`). Post-rename
   failure must report unknown commit and revoke ownership (185–190).
2. `prompt_drive_darwin.odin:217–251` checks `h.token` for ownership and the three files plus grant
   for binding. Use a fresh owner if a refusal revokes it. Exercise coordinator pre-consume
   (1133), final issue (260–298 in prompt_drive) and joined settlement (402–458) separately.
   Require no worker on refused consumption, no issue after ownership loss, and rejection on
   replay of substituted durable evidence. Use session token changes for stale envelopes
   (`coordinator.odin:347–367`). Observe both real job limits against `prompt_issue.odin:41–45`.
3. Deliver a stale envelope through the callback path before valid settlement. Keep live slot
   identity intact. For each other adverse row check terminal evidence and denial of repair.
   Include contradictory scalars where producible, not just clearing the refusal bit.
4. Advance the fixture clock after creation, including loss after the authority walk. Exercise
   an actual held worker at the stall and turn cap. Join and verify the terminal history on reopen.
5. Use ceiling 6 in the bounds fixture. Add stopped scheduler, zero allowance with valid renewal,
   one allowance as control, and repeat/heartbeat with unchanged counters. Check original header
   limit, effective limit and exactly one added charge. Exercise last valid and first refused
   attempt, sequence, engine revision, journal revision and settlement capacity through the native
   pair and engine preflight (`prompt_pair.odin:157–180,192–205,311,349`). A Boolean room input
   alone cannot test its calculation. Check terminal Step_Limit separately from a denied renewal.
6. Keep status and cancel sweeps (`prompt_stress_test.odin:184–231`). Expose only the
   shared test helper to the package. Run on a fresh root, then separately resume from a
   freshly parked fixture with a replacement snapshot and matching grant
   (`execute.odin:603–610,1251–1256`). Validate the uninjected outcome against the same
   offline baseline, including proof the dispatch path ran. Record each allocation/resize hit and the final clean run in a per-verb manifest. Require
   nonempty consecutive coverage, including dispatch and cleanup. Before creation an absent run
   is valid only if no journal was selected. Every selected prefix must reopen. Use deterministic
   cancellation barriers and reject a launch or charge after cancellation.
7. The existing reader prints only a final view. Build a driver-enabled reader and instrument
   successful `prompt_observe` (`prompt_host_darwin.odin:308–321`) with driver-only scalar evidence
   for each replayed record. Validate the prior journal and receipt links, record digest and
   consecutive revisions against `prompt_walk` (`prompt_store_darwin.odin:41–103`). Check exactly
   n−1 rows and agreement with the sealed head. Reject dropped, duplicated or reordered rows.
   Change PATH to a recording decoy after snapshot and before issue, keep the explicit sealed
   grant, verify route fields at issue and through join and zero decoy starts. A different
   supplied grant must still fail (`prompt_host_darwin.odin:340–344`).
8. Capture each build, native logger, CLI stream, fake argv and store independently. Scan closed
   logs including build output and require terminators. Seed one copy per sink and encoding,
   retaining clean originals. Use a typed driver helper under `tests/prompt_stress/` calling
   the host entry directly (`execute.odin:270,315` calls validation at 191) with a valid request and six single changes
   from `prompt_turns_test.odin:158–195` (missing grant, durable window, profile mode, empty
   progress, wrong operation, zero limit). Bracket each with store probe begin/end, checking
   start, exact done count and final newline as in `tests/run_identity/check.py:152–162`.
   Count `Platform.snapshot` calls at `execute.odin:523–527` separately from store opens.
   Require both positive on valid input and zero on each rejection. For grammar cases bracket
   parse and conditional execute inside this helper, since `main_darwin.odin:112–127` returns
   on usage before CLI evidence begins. Missing logs never count as zero.

**The end of the task.** Replace the last two lines of `verify:prompt-stress` by

```sh
python -B tests/prompt_stress/observations.py "$work" $check_modes
```

`observations.py` holds a fixed table from items 1 to 8 to the names above. For each mode it reads
`stress-native-<mode>.log` and `stress-cli-<mode>.log`, requires each native name in the log's list of run tests with a
"successful" summary, and each case as a line `case <name>`. It fails on a missing, duplicate or unknown item, and
checks itself by dropping one name and one item. Add the native names to `native=` and raise "Finished 3 tests"
to exactly 11 (three existing plus eight new). Enable `tests/native_tests.py:12` state logging,
keep the original three names and all existing CLI cases, extend `MANIFEST`, and require one complete
successful summary per mode. Validate ordinal sequences and scan results before accepting the inventory.

**Keep the explicit failure until all eight items pass.** Report any unfinished observation as an open failure.

## 8. Acceptance

### 8.1 Expected results and where they come from

| Check | Expected | Independent source |
| --- | --- | --- |
| `runhost.task_observe_skips_the_header_revision` | observation unchanged for revision 1 with a nil record | the stream contract |
| `runhost.task_time_is_a_budget_from_the_start` | start 915279093, budget 300000: open at 915279093 and 915579092; closed at 915279092, 915579093, 915579094 and 299999 | arithmetic by hand |
| completed packet | exactly the results `true-out` and `right-out`; hiding either gives `internal` and a null handover; restoring gives the same packet | the texts of the fixture agents |
| parked pause | no `r-*` file | only agent and command results are files |
| stale directory row | exit 42 after the committed answer, row `nonterminal`, old receipt refused | the cut lies before the agent starts |
| seeds | 20 traces of 31 states and 8 of 21, all different | the arguments |

### 8.2 Mutation controls

| Control | Must be rejected by | Seen |
| --- | --- | --- |
| nil-record guard removed | `task_observe_skips_the_header_revision` only | segmentation fault in that test |
| `now < header.deadline_ms` restored | `task_time_is_a_budget_from_the_start` only | fails at 915279093, 915579092 and 299999 |
| open build may be the head | the induction step | counterexample |
| tui `not-alone` | `desk_sends_once` | rejected by name |
| tui-list `swapped-arrows` | `arrows_and_sequences` | rejected by name |
| signal to the check | no process left in the checker's group | exit 143, group empty, in 3 arrangements |

The first two must run in the task itself through `tests/task_handover_packets/evidence_check.py`.

### 8.3 Task body

`verify:task-handover-packets` exists at `mise.toml:4518` and stands in the `depends` list of `[tasks.test]`
(line 54). Keep it there. The complete new content differs by the description and one line:

```toml
[tasks."verify:task-handover-packets"]
description = "Verify local task handover packets: boundaries, checked native tests with evidence mutation controls, Lean, Quint replay with mutants, public import probes, authenticated host tests and real debug and speed CLI and loopback processes"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/taskhandover --forbid odin/runhost --forbid odin/runstore --forbid odin/runstate --forbid odin/workboard --forbid odin/cmd --forbid odin/flowapi --forbid vendor
python -B "$deps" odin/runhost --require odin/taskhandover --require odin/runstore --forbid odin/cmd --forbid odin/flowapi --forbid odin/workboard --forbid vendor/odin-graphql
python -B "$deps" odin/cmd/noko --require odin/taskhandover --require odin/runhost --require odin/runtimesession
python -B "$deps" tests/task_handover_packets/replay --require odin/taskhandover --forbid odin/runhost --forbid odin/cmd --forbid vendor
work="$RAVEN_RUN_DIR"
.raven/raven lean prove odin/taskhandover/proofs/TaskHandover.lean
.raven/raven quint check odin/taskhandover/task_handover.qnt
quint run odin/taskhandover/task_handover.qnt --invariant=inv --max-samples=1000 --max-steps=12 --seed=12345 --backend rust --verbosity=1
mkdir "$work/task-replay"
python -B tests/task_handover_packets/replay_check.py "$work/task-replay"
odin build tests/task_handover_packets/probe_ok -vet -o:none -out:"$work/task-probe-ok"
if odin build tests/task_handover_packets/probe_private -vet -o:none -max-error-count:20 -out:"$work/task-probe-private" > "$work/task-probe-private.log" 2>&1; then
  echo "private probe compiled"; exit 1
fi
for name in task_store_open task_write task_evidence task_session_open task_create_schema task_enroll; do
  grep -q "'$name' is not exported by 'runhost'" "$work/task-probe-private.log"
done
for mode in $check_modes; do
  out=$(odin test odin/taskhandover -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$work/taskhandover-$mode" 2>&1) || { echo "$out"; exit 1; }
  echo "$out"
  echo "$out" | grep -Eq "Finished 6 tests"
  python -B tests/task_handover_packets/evidence_check.py "$work" "$mode"
  names=main.task_serve_refusals_perform_no_store_call,main.task_serve_parse_accepts_only_the_exact_grants
  out=$(odin test odin/cmd/noko -vet -vet-packages:main -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_NAMES="$names" -out:"$work/task-cmd-$mode" 2>&1) || { echo "$out"; exit 1; }
  echo "$out"
  echo "$out" | grep -Eq "Finished 2 tests"
  mkdir "$work/task-$mode"
  python -IB scripts/noko_artifact.py build -- odin build odin/cmd/noko -vet -vet-packages:main,taskhandover -o:"$mode" -out:"$work/task-$mode/noko"
  odin build odin/cmd/noko -vet -vet-packages:main,taskhandover -o:"$mode" -define:RUNHOST_DRIVER=true -out:"$work/task-$mode/noko-driver"
done
python -B tests/task_handover_packets/check.py "$work/task-none/noko" "$work/task-none/noko-driver" ${check_release:+"$work/task-speed/noko"} ${check_release:+"$work/task-speed/noko-driver"}
'''
```

Seen: `evidence_check.py` passes and rejects both controls in 39 s. The task as a whole was not run in that experiment.

## 9. Implementation instructions

Implement in this order. Use the patch as a reference only. Keep its wrapper, recovery, fixture
and mirror changes with the corrections below. Exclude Gmail. Adapt the partial stress test,
signal supervisor and induction as specified here. Leave vendor, submodule pins, independent
gates and every other mise task untouched.

1. `odin/runhost/task_evidence_darwin.odin`. In `task_observe`, before the first use of `record`:

   ```odin
   if o == nil || record == nil {return} // revision one is the header
   ```

   In `task_evidence` end the budget line with `&& task_in_time(header, now)` instead of
   `&& now < header.deadline_ms`, and add:

   ```odin
   // deadline_ms is a budget counted from start_ms, not a clock time.
   @(private)
   task_in_time :: proc(header: rs.Header, now: u64) -> bool {
   	_, in_time := fr.remaining_ms(header.start_ms, now, header.deadline_ms)
   	return in_time
   }
   ```

2. Add `odin/runhost/task_evidence_darwin_test.odin` with the two tests of 8.1, and
   `tests/task_handover_packets/evidence_check.py`: production and the two controls in parallel, each in a private
   directory with its own `.raven`; a mirror copies `odin` and links `vendor` and `examples`; the summary must name
   exactly the one expected failed test. Require each mutation to match once. Reject compile errors,
   missing summaries, unrelated crashes and timeouts. Keep complete outputs for all three runs.
   Also test a nil observer with a non-nil record, zero budget and a valid start near max(u64)
   so the implementation cannot rely on adding the budget to the start.
3. `tests/task_handover_packets/check.py`. Replace the seed-result block (687-697) by the assertion that
   `host(1).glob("r-*")` is empty. In `answered_cases`, after "the completed task leaves the list", add the
   worker-result cases of 8.1.
4. Insert the evidence checker at `mise.toml:4546` after the six-test assertion as shown in §8.3. Preserve the mode loop and all other checks.
5. Observing wrappers. Replace `posix.openat` by `sys_openat` and
   `posix.fstatat(d, n, &m, {.SYMLINK_NOFOLLOW})` by `sys_lstatat(d, n, &m)`, and put `note_scan(i32(fd))` directly
   before each `posix.fdopendir(fd)` that lacks it:

   | File | Lines |
   | --- | --- |
   | `odin/runhost/call_tree_darwin.odin` | 409, 411 |
   | `odin/runhost/loop_read_darwin.odin` | 253, 303, 306, 308 |
   | `odin/runhost/manager_borrow_darwin.odin` | 54 |
   | `odin/runhost/session_directory_darwin.odin` | 167, 169 |
   | `odin/runhost/session_maintenance_darwin.odin` | 799, 801 |
   | `odin/runhost/session_report_darwin.odin` | 497 (scan only) |
   | `odin/runhost/task_sqlite_darwin.odin` | 337, 344 |
   | `odin/runstore/prompt_store_darwin.odin` | 181, 481 |

   In `tests/run_identity/check.py`, `audit_direct_calls`, add `path_calls` (file, exact call text, exact count),
   check each count, and remove only those texts from a line before the path rule looks at it:

   | File in `odin/runhost` | Calls, one each |
   | --- | --- |
   | `catalog_preflight_darwin.odin` | `posix.open(cstring(raw_data(buf[:])), {.DIRECTORY, .CLOEXEC})` |
   | `driver_darwin.odin` | `posix.open(cpath, {.WRONLY, .CREAT, .APPEND, .CLOEXEC, .NOFOLLOW}, {.IRUSR, .IWUSR})` |
   | `launch_darwin.odin` | `posix.lstat(cstring(raw_data(buf[:])), &s)` |
   | `session_history_store_darwin.odin` | `posix.lstat(name, &file)`, `posix.lstat(directory, &parent)`, `posix.lstat(name, &st)`, `posix.open(name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})` |
   | `session_maintenance_darwin.odin` | `posix.lstat(cstring(&buf[0]), &meta)` |
   | `session_recovery_darwin.odin` | `posix.lstat(name, &st)`, `posix.open(name, {.CREAT, .RDWR, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))` |

6. Block scope. Set the allocator at procedure level:

   ```odin
   // nodecatalog/local/load_darwin.odin
   context.allocator = front.wrap(front.ctx, context.allocator) if front.wrap != nil else context.allocator
   // pluginexec/local/config_darwin.odin
   faulty := env.fault != nil && env.fault.config_memory.procedure != nil
   context.allocator = env.fault.config_memory if faulty else context.allocator
   // providertransport/launch_darwin_test.odin, twice
   context.allocator = REFUSING if refuse_thread == i + 1 else old
   ```

   At `launch_darwin_test.odin:2016` replace the nonexistent testing logger. Also import `core:log` and write `log.info("slot witness replay completed")`.
7. `tests/sessionhandover/fixture/fixture_darwin.odin`, `advance_run`, after `sample`:

   ```odin
   // A new owner of a live run may append only after recovery lifts its fence.
   recovered, current := runstore.recover(&owner, token, stamp, head, binding, rs.Sample{now_ms = 1}, scratch)
   if recovered.status.reason != .None {return false}
   if recovered.outcome == .Committed {head, scratch = scratch, head}
   stamp = current
   ```

   Use the plain recovery sample. Apply cancellation only to the subsequent command. Exercise both branches and retain a negative check for direct append while fenced.
8. `tests/graphql_session_snapshot/check.py`: the child enters at `end` with the single transition `end` to
   `start`; `--stall-seconds` 30. `tests/session_activity_delivery/check.py:121`: `UNKNOWN_FIELD`; leave the
   typed-key checks.
9. `tests/prompt_route/check.py`: `modes = check_modes.select(("none", "speed"))` and
   `len(stores) == 1 + 2 * len(modes)`. Require two stores per selected mode, nonempty files and all seeded scans.
   At `tests/graphql_document/check.py:141` exclude only standalone Lean line comments
   (lines beginning with `--` after whitespace). The prototype's unanchored substitution could
   hide code after a quoted double dash. Test a comment, executable forbidden tokens and code
   after a string containing two dashes. Preserve proof compilation and the full axiom audit. In `tests/graphql_admin_configuration/check.py` and `tests/graphql_runtime_catalog/check.py` insert `tests`
   first and `scripts` second at lines 20–22, so that `scripts` is found first.
10. `odin/localweb/check.py:61–64`, `TESTS["webcli"]`: add these 17 names, so that the list equals the 25 declared tests:
    `directory_count_needs_a_complete_scan`, `output_stalls_and_setup_failures_are_bounded`,
    `output_reaches_a_real_pipe_and_restores_its_flags`, `session_allocation_sweep_refuses_faulty_constructors`,
    `session_lock_wait_stops_at_its_limit`, `session_fixture_refusals_close_once_and_keep_no_session`,
    `committed_success_refuses_unfinished_failed_and_other_runs`, `session_release_failure_is_recorded_apart_from_the_commit`,
    `session_release_failure_is_told_after_the_join`, `run_root_probe_refuses_a_failed_release`,
    `writer_fixture_uses_no_path_after_a_refused_allocation`, `launch_leaves_a_replaced_run_directory_as_it_is`,
    `launch_rechecks_the_privacy_of_the_run_root`, `definition_read_refuses_a_file_that_changed`,
    `reload_keeps_the_old_plan_when_the_definition_grows`, `definition_read_publishes_nothing_after_a_failed_close`,
    `a_substituted_store_is_refused_before_any_projection`. If `noko-p3-harness` changed the same list, keep the union and compare it with the declared
    tests.
11. `tests/session_directory/probe_private/main.odin`: import `sessiondirectory` without an alias. In `check.py`, make the question worker an `agent`
    with question item 0, give `launch_grant()` a fake `claude` that records any start, and assert that none
    happened. The stale case answers with the driver and `RH_CRASH_POINT=after_answer`, expects exit 42, a changed
    receipt and a `nonterminal` row. Assert zero starts again after this cut and reject the
    restored stale receipt. Use private configuration for the model in both this grant and the
    snapshot fixture (§9.8). Keep the directory default-store refusal HOME empty.
12. `tests/tui_topics`. `consumer_test.odin`: end the script of `desk_sends_once` with `"\x07"` (Ctrl-G closes a draft
    without the clock), and let `fake_read` return false after `READS_PAST_SCRIPT :: 4` reads beyond the script.
    `check.py`: link `examples` into the mirror; write all seeds with one `quint run` and require different
    `states`; `LIMIT` 900 for builds and tools, `TEST_LIMIT` 120 for a built test binary.
    `tests/tui_list/check.py`: link `examples` as well.
13. `scripts/local_quint.py`: add `stop_on_signal()`, and let `_run` poll every 0.2 s, end its group on a timeout, a
    signal or any exception, and launch nothing after a signal. `odin/searchindex/model.qnt`: append the
    definitions of section 6. `tests/searchindex/check.py`: `main` opens the signal guard and a one-thread pool;
    `gate(pool)` holds the old body; seeds come from one process with invariant `inductive`; goals come from
    `quint run`. Join `prove_model` before writing the summary. Preserve all 18 actions, named
    witnesses, strict checks of solver evidence, port isolation, shrinking and replay controls.
    Require each goal's named violation with a fresh 2–9 state ITF, then replay all eight through
    production along with the 20 complete traces. Require each of the eight TUI traces to have
    21 states before comparing state arrays. Retain the original seed coverage if coalescing
    invocations would lose a fixed regression seed.

    At `scripts/local_quint.py:189–215,242` guard the main thread around the pool and standalone
    verification. Restore prior handlers on exit. A reaped leader alone does not demonstrate
    group exit. On cancellation or timeout terminate the owned group, escalate after bounded
    grace even when a descendant outlives the leader, reap and verify group disappearance.
    In `tests/retrieval/test_parallel_quint.py:237,464–472` include deterministic tests in
    SupervisedAttempts so `verify:retrieval` runs them via `tests/retrieval/check.py:181`.
    Signal a foreground supervisor running one checker, a worker pool and a leader with a
    TERM-resistant child. Require exit 143, no subsequent launch, no survivors and intact
    timeout/exception classification. Keep real parallel verification too. Invoke the full
    helper suite from `tests/searchindex/check.py` inside the runner since retrieval selects
    only the cheap subset.
14. `tests/prompt_stress/check.py`: `owner_settled` and the committed image of 3.2. Then the eight items of section 7, one
    after the other, each with its inventory row. Wire the task last.
15. Use the following foreground command on the clean implementation commit. Leave release
    mode unset. Use repository modes, offline providers, no UI and isolated HOME for each
    program. Resolve the build root before changing HOME as specified by AGENTS.md. Keep
    shared slot coordination in the runner. Store evidence under `.raven`.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 2 \
  --report .raven/completion/sessions-checks.json \
  verify:configuration-admin verify:graphql-answer-task verify:graphql-document \
  verify:graphql-runtime-catalog verify:graphql-session-snapshot verify:prompt-route \
  verify:prompt-stress verify:provider-transport verify:run-identity \
  verify:search-index verify:session-activity-delivery verify:session-directory \
  verify:session-handover verify:task-handover-packets verify:tui-topics \
  verify:web-bootstrap verify:workflow-http test:runhost \
  test:runstore verify:retrieval verify:node-catalog \
  verify:plugin-exec-acquire verify:tui-list verify:safety \
  verify:packages verify:check-modes
```

Record HEAD, the runner exit, finished report, duration and complete absolute log path per task.
`verify:packages` runs in the shared builds and uses `builds.log`
(`scripts/migration/run_checks.py:28–36,125–139`). Require its successful completion too.
The report gives outcomes, not numeric failure codes (lines 148–164). A passed job has exit 0.
For failures retain the actual task status from the log or a focused foreground runner invocation
and distinguish runner status from child status. Mark missing status or truncated evidence incomplete.
Record load and elapsed time for TUI topics and search index. Above ten minutes identify the
longest step. Preserve every case. Only the reviewed and checked commit can be accepted.

## 10. Files

Production: `odin/runhost/{task_evidence,call_tree,loop_read,manager_borrow,session_directory,session_maintenance,session_report,task_sqlite}_darwin.odin`,
`odin/runhost/prompt_host_darwin.odin` (driver cuts and receipt evidence), `odin/runstore/prompt_store_darwin.odin`, `odin/runstore/append_darwin.odin` (cuts and fault only),
`odin/nodecatalog/local/load_darwin.odin`, `odin/pluginexec/local/config_darwin.odin`, `odin/searchindex/model.qnt`.

New: `odin/runhost/task_evidence_darwin_test.odin`, `odin/runhost/prompt_observation_test.odin`,
`tests/task_handover_packets/evidence_check.py`, `tests/prompt_stress/observations.py`.

Changed checks: those named in section 9, `odin/runhost/prompt_stress_test.odin` (the sweep helpers), `scripts/local_quint.py`, `mise.toml`
(only the two tasks in §§7–8), `tests/retrieval/test_parallel_quint.py` and the driver helpers
under `tests/prompt_stress/`. No file is deleted.

## 11. Left open

This is a design update only. The original prototype partially exercises row 3 and the
cancel race. All eight observations, both task integrations, the sibling gates and full
verification on the implementation commit remain open. If a live-path assertion reveals a
defect outside the assigned files, retain the failing evidence and report the scope gap.
The search proof is bounded as stated in §6. No prototype result closes a gate.
