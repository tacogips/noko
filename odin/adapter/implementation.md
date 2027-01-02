# Noko adapter: implementation notes

Implements `design.md` (approved in `design-review.md`) in package `adapter`
(`odin/adapter`). Role: implementation and tests only. I did not edit
`design.md`, `design-review.md` or `proofs/Adapter.lean`, and I wrote no Lean.
Every change is inside `odin/adapter/`. No dependency, `mise.toml`, CLI, vendor
or git change.

## Verification status (read this first)

**Nothing in this package has been compiled, type-checked or run.** My shell
refused every toolchain command (`odin`, `mise exec`, `quint`, and even
`odin version`) with `This command requires approval`, and I did not seek wider
permissions. I wrote all files with Write/Edit and reviewed them by reading.
There is no log, exit status, trace, binary or failing-trace regression to
report, and `mise run test:adapter` was not run. Treat every file as unbuilt.

Expect a first-build round of small compile errors (Odin) and parse errors
(Quint). The places I am least sure of are listed under "Risks to check first".
Delivery gate: run `sh scripts/check-noko.sh adapter` (it runs the design gate,
`odin check`, the dependency check, the replay build, `quint test`, replay of the
generated and simulated traces, `quint run` and both test builds). Keep logs under
`.raven/noko-adapter/`.

## Files

| File | Role |
|---|---|
| `types.odin` | Public contract of design §4: enums, `Step`, `Launch`, `Limits`, `Clock`, `Step_Outcome`, `authorize`, `free_step_outcome`, `parse_route`, `reason_category`, `reason_message`, limit constants. |
| `machine.odin` | Pure machine of §7. No I/O, clock, allocation, callbacks or Miko calls. `Machine`, `machine_*`, `classify`, `budget_accept`, `deadline_at`, `deadline_expired`, `machine_safe`, `machine_evidence`. |
| `plan.odin` | Pure admission, checks 3 to 18 (`admission_reason`), `resolve_limits`, and the fixed plan (`make_session_config`, `make_turn_input`). |
| `run.odin` | Effect shell. `run_step` and the private seam `run_step_core`. The only place that calls the driver, sinks, cancel poll, clock and `agent.run_turn`. |
| `claude_darwin.odin` | `run_claude_step` (`#+build darwin`), the concrete Claude Code path. |
| `adapter.qnt` | Quint model: `safe` (S1 to S10 and the close obligation), nondeterministic `step`, 19 named `*_run` scenarios. |
| `replay/main.odin` | ITF replay runner over `../../../vendor/raven/quint-odin`. |
| `*_test.odin` | `helpers_test`, `machine_test`, `admission_test`, `run_test`, `claude_test` (darwin). |

## How the design maps to code

* **Public entry points.** `run_step(driver, step, auth, launch, limits, clock,
  sink, cancel, a)` takes an injected Miko driver. `run_claude_step(step, auth,
  launch, limits, sink, cancel, a)` builds `claude.Options{timeout_ms =
  deadline + 1000, max_frame_bytes = 8 MiB, max_turn_bytes = 64 MiB}` on its own
  stack and calls `run_step` with `claude.driver`. Pair each with
  `free_step_outcome(outcome, a)`.
* **Pure/effect split.** Every decision the shell acts on is the return value of
  a `machine_*` procedure or of `admission_reason`. The shell owns one `Run` on the
  stack and lends its address to Miko as the wrapper driver's handle. The wrapper
  driver, the driver-side sink, the host-side sink and the cancel wrapper follow §7.
  `wait` is nil. Wrapper errors returned to Miko carry no message, so no driver text
  is ever copied into `a` or the outcome.
* **Single dispatch, no hidden retry.** `retry = {1, 0, 0}`. The machine refuses a
  second open, prompt or close (a counted fault, no inner call). A non-fresh
  `Authorization` makes zero inner calls and is never refreshed. A refused
  admission still spends the value.
* **Cancellation propagation and join.** Polling only. Once a cause is recorded
  the cancel wrapper returns true, no inner open or prompt starts and no event is
  accepted. `run_step` does not return while a handle is held: if `run_turn`
  returns holding one, the shell records a violation and closes through the
  wrapper, using a stack arena as scratch (no heap).
* **Permission.** `Step.permission` must be stated and equal `Deny_All`, and the
  grant must be at least that. Any other byte, in range or not, is
  `Permission_Required` or `Permission_Escalation`. The plan is always no tools,
  no permission negotiation, no web search, no arguments, no provider overrides,
  no resume or reuse. `PermissionDenied` events are refused before Miko sees them.
* **Terminal evidence.** `reason == .None` only through `classify` row D9, which
  needs all nine evidence bits. `Step_Outcome.evidence` is `machine_evidence`.
* **Bounded output.** Every event is charged its text length (`budget_accept`)
  before Miko sees it, against `max_stream_bytes` and `max_events`. The result is
  checked against `max_result_bytes` and UTF-8 at the end.
* **Allocation.** The adapter calls no allocator. Miko allocates from `a`, and
  `result_text` is moved out of the Miko outcome. `free_step_outcome` frees it.

## Deviations and additions (none contradicts the design)

1. **Extra pure procedures.** `machine_clock`, `machine_deadline_live`,
   `machine_facts`, `machine_evidence`, `machine_turn_completed`,
   `machine_cleanup_failed`, `classify_stop`, `kind_reason`, `cause_reason`,
   `stop_reason_of`, `is_admission_reason`, `resolve_limits`, `admission_reason`,
   `make_session_config`, `make_turn_input`. The design lists the §7 names as
   "the contract"; these are additions needed to replay the same code the shell
   runs. `budget_accept`'s third parameter is named `limit` (not `cap`) to avoid
   shadowing the builtin.
2. **`run_step_core`** is a package-private seam (`Core_Proc`) so tests can stand
   in for `agent.run_turn` (a core that skips close, prompts twice, or lets the
   driver emit late). `run_step` always passes `agent.run_turn`.
3. **Duplicate dispatch** reaches `Done` inside `machine_admit` and never calls
   `machine_finish` (Lean `admit` with a non-fresh authorization). The shell reads
   `m.reason` in that case. Preflight (checks 3 to 18, including the host cancel
   poll of check 18) is computed only when the authorization is fresh.
4. **Safety net in the shell.** If `machine_finish` refused (an impossible state
   after the leak path) and this call had the fresh authorization, the shell still
   sets it `Spent`. The Lean `finish` fault leaves it `In_Flight`. The machine
   follows Lean. The extra line is outside the machine and unreachable from legal
   shell flow.
5. **`machine_admit` with a non-admission preflight** (for example `Timed_Out`)
   counts a fault and refuses. Lean's `admit` takes a Bool, so this guard is not
   modeled. `classify` row D1 likewise returns `Contract_Violation` for a stray
   non-admission value in `Facts.admission`. Neither can be reached from the shell.
6. **Event accounting at a cancellation race.** An event can pass the adapter
   (counted in `events` and `stream_bytes`) and then be refused by Miko because
   Miko's own poll saw the cancel. It is charged against the budgets and never
   reaches the host sink. This is conservative and matches Lean's `event` (the
   Lean step has no view of Miko's decision). The tests state it.
7. **`faults` versus `violation`.** An illegal call increments `faults` and
   nothing else. `machine_leak` and an event outside `Prompting` set `violation`.
   `No_Violation` needs both clear. Lean uses one Boolean; the two are equivalent
   for `classify`.
8. **Quint extras.** Ops `check` (a state that changes nothing, used by the named
   runs so that no row repeats an operation) and `restart`. `init` also appears
   mid-trace where a run chains scenarios; the replay accepts `init` and
   `restart` at any position and requires `init` first. `reason` is `"Pending"`
   until `Done`.

## Tests mapped to design §8 and §10

| Statement | Where |
|---|---|
| T1, T2, T3, T8 arithmetic | `machine_test`: boundary values 0, limit - 1, limit, limit + 1, `max(u64)`; fold; saturation at `max(u32)`. |
| T4, T5 decision list | `machine_test.test_classify_exhaustive`, over a quotient of the finite `Facts` domain: the admission-passed half is exhaustive over violation (2), cause (7), inner and core error kinds (16 each), attempts {0, 1, 2, max}, opened/prompt_ok/close_ran (8), close error {None, CloseTimeout, Process}, stop (6) and four result classes. The admission-refused half varies violation, cause, inner error, stop, opened and close_ran for each of the 17 admission reasons. The oracle states the nine bits and rows D1 to D10 directly and never calls `classify` to decide. The quotients (close error kind and result bytes only matter as zero/nonzero and over/under) are my choice, not the design's. |
| T6 permission, S8 plan | `admission_test` (all 256 permission bytes, every tool policy and feature), `test_plan_never_widens_authority`, E1 in `run_test`. |
| T7, S7 single use | `run_test` duplicate, re-entrant and non-fresh cases, `admission_test` spending. |
| T9, S1 to S10 | `adapter.qnt` `safe` and the replay, which also checks `machine_safe` after every step. |
| E1 plan | `test_plan_received_by_the_driver`. |
| E2 no ambient effects | `test_refusal_makes_no_driver_or_sink_calls_and_spends` (one clock read, zero driver/sink calls). |
| E3 diagnostics | `test_no_marker_reaches_any_outcome_field_or_warning`. |
| E4 allocation | `test_machine_procedures_do_not_allocate`, `test_adapter_uses_only_the_given_allocator` (the run executes under a panicking `context.allocator`), `test_allocation_failure_at_every_point` (80 failure points, tracking allocator via the test runner). |
| E5 bounded retention | `test_endless_stream_is_bounded`. |
| Mapping, every Miko kind at open and prompt, stop reasons, blank and non-UTF-8 result | `run_test`. |
| Cancellation, deadline, limits, escalation, violations, duplicates | `run_test`. |
| Review regressions | Unicode blank prompt, `2 * result - 1`, nil handle, open failures not `Contract_Violation`, late host cancel with `turn_completed`, saturating `late_events`: `admission_test`, `run_test`, `machine_test`. |
| Claude path and fixture | `claude_test` (darwin). Fixture test requires `NOKO_ADAPTER_FIXTURE` and fails when it is empty. |

The Claude missing-executable test uses the fixture's own directory (its
sibling `does-not-exist` and the existing empty `ok`) rather than a path under
`.raven/noko-adapter/`, because the gate script creates `ok` in its temporary work
directory under `.raven/`. "No child exists afterwards" is not asserted by the test:
Miko reaps each child before `prompt` returns and the test can only observe that
indirectly (counts 1/1/1 and the outcome).

## Model coverage (planned, not measured)

Backend, bounds, seed and sample counts come from `scripts/check-noko.sh`:
`quint test` with the typescript backend and seed 12345 on the 19 `_run`
scenarios, `quint run --invariant=safe` with 1000 samples of 60 steps, and
100 simulated traces of 60 steps replayed. I have no numbers because nothing ran.
The model does not cover: `u32` saturation (Lean `satInc` and Odin tests), the
driver and clock, Miko's core, and `unknown_outcome` and `retry_safe` (they depend
on driver error details; Odin tests cover them).

## Proof scope (for Opus)

I used `proofs/Adapter.lean` only as the statement to implement. Possible
mismatches for the proof owner to rule on (none is a failing theorem as far as I can
tell):

* The Lean `M` has no `delivered` counter, `faults` count, `closeErr` kind or
  `Facts` fields. Production records them; replay compares them against the
  Quint model, not against Lean.
* `machine_delivered` is one operation (count, then `sinkClosed` when refused).
  Lean has only `sinkClosed`. The count adds no Lean-visible state.
* Items 3 to 5 and 7 under "Deviations" are places where the production machine
  is slightly richer than the Lean model.
* Lean `finish` accepts only `held = false` in `Admitted` or `released`; the
  production precondition is identical.

No regression trace is checked in under `tests/`: no divergence was observed
because nothing could run.

## Risks to check first (unbuilt code)

1. Odin syntax and API names I could not confirm against the toolchain:
   `time.tick_now`, `time.tick_since`, `time.duration_milliseconds`,
   `mem.arena_init`/`mem.arena_allocator`/`mem.Arena`, `mem.panic_allocator`,
   `reflect.enum_from_name`, `testing.expectf`, `strings.last_index_byte`,
   `bit_set` literal with a variable element (`{feature}` in `admission_test`).
2. `-vet` shadowing in nested scopes of the tests and the replay.
3. Quint: record literals right after `if (...)`, `else` on a new line inside the
   `tr` block, `val` after `nondet` in `step`, `Set.exclude`, and the long
   `commit` action.
4. Miko behaviours the tests assume: a `result_text` of `"\xff\xfe"` is returned
   unchanged by Miko's scrubber with an empty secret set; a fully failing
   allocator never makes Miko leak (`test_allocation_failure_at_every_point`
   would then report Miko's leak, not the adapter's); Miko uses no implicit
   `context.allocator` (`test_adapter_uses_only_the_given_allocator`).
5. `test_classify_exhaustive` enumerates about 6.4 million fact sets. It should take
   seconds in `-o:speed` and noticeably longer in `-debug`. If the debug build is
   too slow, narrow the quotient and state it.

## Reporting checklist for the gate run

Record, per command: the foreground command line, the final exit status and the
complete log path under `.raven/noko-adapter/`. An incomplete log is not a pass.
Report proof scope (T1 to T9, from the Lean gate), model coverage (backend,
bounds, seed, samples and steps from the Quint commands) and test results
(`odin test`, `-debug` and `-o:speed`) separately.
